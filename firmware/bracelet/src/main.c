/*
 * Bracelet firmware: Opus over BLE with an offline backlog.
 *
 * - The receiver sends START / STOP; capture continues through link loss.
 * - Frames go to a backlog (RAM, then the 2 MB QSPI flash) and are freed only
 *   when the receiver acknowledges them. Backlog full: the mic stops, nothing
 *   is overwritten. A board reboot or power loss empties the backlog.
 * - The LED stays off, also while capturing (the user's choice, saves power).
 * - Encrypted link, two bonds, pairing window over USB (4800 baud), 2400 erases.
 *
 * Capture: DOUT=D4, BCLK=D1, WS=D2 (see mic_test for the I2S + timer trick).
 * Notification (little endian): session u32, seq u32, index u32, flags u8,
 *   count u8, encode_us u16, dropped u16, misaligned u16, backlog u32,
 *   then count x [len u8, Opus]. count 0 = status heartbeat.
 *   flags: 1 recording, 2 backlog full, 4 flash error, 8 USB powered,
 *   16 charging (USB power without a computer): the mic is off.
 *   32 sound gate open (audio is being kept), 64 gate active, 128 three level
 *   bytes follow the header (-dBFS: peak level, noise floor, threshold), only
 *   while the receiver displays them (op 5). No extra packet is ever sent.
 * Sound gate (gate.c): silence is not encoded, stored or sent. seq stays
 * contiguous over skipped silence while index (capture position) jumps, so
 * silence and loss are different things. 1 s of pre-roll is kept (preroll.c).
 * Battery level: standard Battery Service, meaningful only without USB power.
 * Control write: op u8 (1 START, 2 STOP, 3 ACK, 4 GATE with session = 0 off / 1 on,
 * 5 LEVEL VIEW likewise, 6 SENSITIVITY with session = dB above the reference, 1..40,
 * 7 MINIMUM SOUND DURATION in tenths of a second, 0..60, 8 MINIMUM LEVEL in
 * displayed dB (dBFS + 102), 20..80, on top of the adaptive one, 0 = none),
 * session u32, seq u32.
 * P0.13 is never touched. P0.14 is only ever driven low (see battery.h).
 */
#include <string.h>
#include <zephyr/kernel.h>
#include <zephyr/device.h>
#include <zephyr/drivers/gpio.h>
#include <zephyr/drivers/uart.h>
#include <zephyr/drivers/flash.h>
#include <zephyr/drivers/clock_control.h>
#include <zephyr/drivers/clock_control/nrf_clock_control.h>
#include <zephyr/sys/ring_buffer.h>
#include <zephyr/sys/reboot.h>
#include <zephyr/sys/byteorder.h>
#include <zephyr/usb/usb_device.h>
#include <zephyr/bluetooth/bluetooth.h>
#include <zephyr/bluetooth/conn.h>
#include <zephyr/bluetooth/gatt.h>
#include <zephyr/bluetooth/uuid.h>
#include <zephyr/bluetooth/services/bas.h>
#include <zephyr/settings/settings.h>
#include <hal/nrf_gpio.h>
#include <soc.h>
#include "opus.h"
#include "store.h"
#include "battery.h"
#include "gate.h"
#include "preroll.h"

#define PIN_SCK NRF_GPIO_PIN_MAP(0, 3)
#define PIN_WS NRF_GPIO_PIN_MAP(0, 28)
#define PIN_SD NRF_GPIO_PIN_MAP(0, 4)
#define PIN_LRCK_UNUSED NRF_GPIO_PIN_MAP(1, 15)
#define BLOCK_WORDS 512
#define GPIOTE_SCK 6
#define GPIOTE_WS 7
#define PPI_CH_COUNT 14
#define PPI_CH_TOGGLE 15
#define FRAME 320
#define HEADER 24
#define MAX_NOTIFY 244
#define FLAG_RECORDING 1
#define FLAG_FULL 2
#define FLAG_FLASH_ERROR 4
#define FLAG_USB 8
#define FLAG_CHARGING 16
#define FLAG_GATE_OPEN 32
#define FLAG_GATING 64

static uint32_t rx[2][BLOCK_WORDS];
static volatile uint8_t next_buf;
static volatile uint32_t dropped, misaligned, irq_count;
RING_BUF_DECLARE(pcm_ring, 16 * FRAME * 2); /* 320 ms: covers flash stalls */
K_SEM_DEFINE(pcm_ready, 0, 1);
K_SEM_DEFINE(send_work, 0, 1);
K_SEM_DEFINE(spill_work, 0, 1);
/* Set when recording, gate or power state changes: a status packet is sent at once. */
static volatile bool status_changed;
/*
 * Power: threads sleep until there is work. Status heartbeat every 5 s (1 s while
 * the live level is displayed); audio is sent in bursts of about 0.5 s.
 */
#define HEARTBEAT_MS 5000
#define HEARTBEAT_VIEWING_MS 1000
#define BATCH_FRAMES 25
#define BATCH_MS 500
K_MUTEX_DEFINE(lock); /* protects the store and the fields below */
static uint8_t encoder_mem[28000] __aligned(8); /* mono fixed-point needs < 24.7 KB */

static bool recording, full;
static uint32_t session, frame_index, next_seq, acked_next, cursor;
static volatile uint16_t last_encode_us;
static volatile bool gating = true, gate_open;
static struct gate sound_gate;
static struct preroll delay_line;
static int32_t level_peak = -12000;
static volatile bool viewing_level;
static volatile int32_t gate_margin_cdb = GATE_ON_CDB;
static volatile uint16_t gate_min_frames = GATE_MIN_FRAMES;
static volatile int32_t gate_fixed_cdb; /* 0 = no minimum level */
/* Latest start/stop request from the receiver, applied by the main thread. */
static uint8_t request;
static uint32_t request_session;

static const struct device *const cdc = DEVICE_DT_GET(DT_NODELABEL(cdc_test));
static const struct device *const qspi = DEVICE_DT_GET(DT_NODELABEL(p25q16h));
static const struct gpio_dt_spec led = GPIO_DT_SPEC_GET(DT_ALIAS(led1), gpios);

/* A computer that configured the USB device is not "a charger" (development). */
static volatile bool usb_host;
static volatile bool usb_powered, charging;

static void usb_status(enum usb_dc_status_code status, const uint8_t *param)
{
	if (status == USB_DC_CONFIGURED) {
		usb_host = true;
	} else if (status == USB_DC_DISCONNECTED) {
		usb_host = false;
	}
	/* Cable plugged or removed (also on a plain charger): wake the main loop. */
	if (status == USB_DC_CONNECTED || status == USB_DC_DISCONNECTED) {
		k_sem_give(&pcm_ready);
	}
}

static void power_poll(void)
{
	static int64_t plugged_at = -1;
	bool vbus = NRF_POWER->USBREGSTATUS & POWER_USBREGSTATUS_VBUSDETECT_Msk;

	if (!vbus) {
		plugged_at = -1;
		usb_host = false;
	} else if (plugged_at < 0) {
		plugged_at = k_uptime_get();
	}
	usb_powered = vbus;
	/* 8 s for a computer to enumerate before calling it a charger. */
	charging = vbus && !usb_host && k_uptime_get() - plugged_at > 8000;
}

static int battery_millivolts(void)
{
	static volatile int16_t sample;
	int32_t sum = 0;

	NRF_SAADC->RESOLUTION = SAADC_RESOLUTION_VAL_12bit;
	NRF_SAADC->CH[0].PSELP = SAADC_CH_PSELP_PSELP_AnalogInput7;
	NRF_SAADC->CH[0].PSELN = SAADC_CH_PSELN_PSELN_NC;
	/* gain 1/6, 0.6 V reference: 3.6 V full scale; long acquisition (high impedance). */
	NRF_SAADC->CH[0].CONFIG = (SAADC_CH_CONFIG_GAIN_Gain1_6 << SAADC_CH_CONFIG_GAIN_Pos) |
		(SAADC_CH_CONFIG_REFSEL_Internal << SAADC_CH_CONFIG_REFSEL_Pos) |
		(SAADC_CH_CONFIG_TACQ_40us << SAADC_CH_CONFIG_TACQ_Pos);
	NRF_SAADC->ENABLE = 1;
	for (int i = 0; i < 8; i++) {
		NRF_SAADC->RESULT.PTR = (uint32_t)&sample;
		NRF_SAADC->RESULT.MAXCNT = 1;
		NRF_SAADC->EVENTS_STARTED = 0;
		NRF_SAADC->TASKS_START = 1;
		for (int t = 0; t < 100 && !NRF_SAADC->EVENTS_STARTED; t++) {
			k_busy_wait(2);
		}
		NRF_SAADC->EVENTS_END = 0;
		NRF_SAADC->TASKS_SAMPLE = 1;
		for (int t = 0; t < 100 && !NRF_SAADC->EVENTS_END; t++) {
			k_busy_wait(2);
		}
		sum += MAX(sample, 0);
	}
	NRF_SAADC->EVENTS_STOPPED = 0;
	NRF_SAADC->TASKS_STOP = 1;
	for (int t = 0; t < 100 && !NRF_SAADC->EVENTS_STOPPED; t++) {
		k_busy_wait(2);
	}
	NRF_SAADC->ENABLE = 0;
	return (int64_t)(sum / 8) * 3600 * 1510 / (4096 * 510);
}

/* Every 30 s, smoothed. */
static void battery_poll(void)
{
	static int64_t next;
	static int smooth;

	if (usb_powered) {
		smooth = 0; /* the charger voltage says nothing about the level */
		next = 0;
		return;
	}
	if (k_uptime_get() < next) {
		return;
	}
	next = k_uptime_get() + 30000;
	int mv = battery_millivolts();

	smooth = smooth ? (3 * smooth + mv) / 4 : mv;
	bt_bas_set_battery_level(battery_percent(smooth));
}

static int block_read(uint32_t block, void *dst)
{
	return flash_read(qspi, block * STORE_BLOCK, dst, STORE_BLOCK);
}

static int block_write(uint32_t block, const void *source)
{
	int err = flash_erase(qspi, block * STORE_BLOCK, STORE_BLOCK);

	return err ? err : flash_write(qspi, block * STORE_BLOCK, source, STORE_BLOCK);
}

static const struct store_flash flash_io = {block_read, block_write};

static void i2s_isr(const void *arg)
{
	ARG_UNUSED(arg);
	if (!NRF_I2S->EVENTS_RXPTRUPD) {
		return;
	}
	NRF_I2S->EVENTS_RXPTRUPD = 0;
	(void)NRF_I2S->EVENTS_RXPTRUPD;
	uint8_t idx = next_buf;

	if (++irq_count > 2) {
		const uint16_t *w = (const uint16_t *)rx[idx];
		int16_t out[BLOCK_WORDS / 2];

		for (int i = 0; i < BLOCK_WORDS / 2; i++, w += 4) {
			int32_t v = (int32_t)(((uint32_t)w[0] << 16) | (w[1] & 0xFF00)) >> 8;

			if ((w[1] & 0x00FF) || w[2] || w[3]) {
				misaligned++;
			}
			out[i] = CLAMP(v >> 5, INT16_MIN, INT16_MAX); /* +18 dB */
		}
		if (ring_buf_space_get(&pcm_ring) >= sizeof(out)) {
			ring_buf_put(&pcm_ring, (uint8_t *)out, sizeof(out));
			k_sem_give(&pcm_ready);
		} else {
			dropped++;
		}
	}
	NRF_I2S->RXD.PTR = (uint32_t)rx[idx];
	next_buf = idx ^ 1;
}

static void ws_generator_start(void)
{
	/* WS starts low (left channel). */
	NRF_GPIOTE->CONFIG[GPIOTE_WS] =
		(GPIOTE_CONFIG_MODE_Task << GPIOTE_CONFIG_MODE_Pos) |
		(PIN_WS << GPIOTE_CONFIG_PSEL_Pos) |
		(GPIOTE_CONFIG_POLARITY_Toggle << GPIOTE_CONFIG_POLARITY_Pos) |
		(GPIOTE_CONFIG_OUTINIT_Low << GPIOTE_CONFIG_OUTINIT_Pos);

	/*
	 * Observe SCK. The I2S peripheral keeps driving the pin; its input
	 * buffer must be connected. NOT YET PROVEN ON HARDWARE.
	 */
	NRF_GPIOTE->CONFIG[GPIOTE_SCK] =
		(GPIOTE_CONFIG_MODE_Event << GPIOTE_CONFIG_MODE_Pos) |
		(PIN_SCK << GPIOTE_CONFIG_PSEL_Pos) |
		(GPIOTE_CONFIG_POLARITY_HiToLo << GPIOTE_CONFIG_POLARITY_Pos);

	NRF_TIMER2->TASKS_STOP = 1;
	NRF_TIMER2->MODE = TIMER_MODE_MODE_Counter;
	NRF_TIMER2->BITMODE = TIMER_BITMODE_BITMODE_16Bit;
	NRF_TIMER2->CC[0] = 32;
	NRF_TIMER2->SHORTS = TIMER_SHORTS_COMPARE0_CLEAR_Msk;
	NRF_TIMER2->TASKS_CLEAR = 1;
	NRF_TIMER2->TASKS_START = 1;

	NRF_PPI->CH[PPI_CH_COUNT].EEP = (uint32_t)&NRF_GPIOTE->EVENTS_IN[GPIOTE_SCK];
	NRF_PPI->CH[PPI_CH_COUNT].TEP = (uint32_t)&NRF_TIMER2->TASKS_COUNT;
	NRF_PPI->CH[PPI_CH_TOGGLE].EEP = (uint32_t)&NRF_TIMER2->EVENTS_COMPARE[0];
	NRF_PPI->CH[PPI_CH_TOGGLE].TEP = (uint32_t)&NRF_GPIOTE->TASKS_OUT[GPIOTE_WS];
	NRF_PPI->CHENSET = BIT(PPI_CH_COUNT) | BIT(PPI_CH_TOGGLE);
}

static void i2s_start(void)
{
	nrf_gpio_cfg(PIN_SCK, NRF_GPIO_PIN_DIR_OUTPUT, NRF_GPIO_PIN_INPUT_CONNECT,
		     NRF_GPIO_PIN_NOPULL, NRF_GPIO_PIN_S0S1, NRF_GPIO_PIN_NOSENSE);
	nrf_gpio_pin_clear(PIN_SCK);
	nrf_gpio_cfg_output(PIN_LRCK_UNUSED);
	/* SD is tri-stated half the time: pull down so unused bits read 0. */
	nrf_gpio_cfg_input(PIN_SD, NRF_GPIO_PIN_PULLDOWN);

	NRF_I2S->PSEL.MCK = 0xFFFFFFFF;
	NRF_I2S->PSEL.SCK = PIN_SCK;
	NRF_I2S->PSEL.LRCK = PIN_LRCK_UNUSED;
	NRF_I2S->PSEL.SDIN = PIN_SD;
	NRF_I2S->PSEL.SDOUT = 0xFFFFFFFF;

	NRF_I2S->CONFIG.MODE = I2S_CONFIG_MODE_MODE_Master;
	NRF_I2S->CONFIG.RXEN = 1;
	NRF_I2S->CONFIG.TXEN = 0;
	NRF_I2S->CONFIG.MCKEN = 1;
	NRF_I2S->CONFIG.MCKFREQ = I2S_CONFIG_MCKFREQ_MCKFREQ_32MDIV31;
	NRF_I2S->CONFIG.RATIO = I2S_CONFIG_RATIO_RATIO_32X;
	NRF_I2S->CONFIG.SWIDTH = I2S_CONFIG_SWIDTH_SWIDTH_16Bit;
	NRF_I2S->CONFIG.ALIGN = I2S_CONFIG_ALIGN_ALIGN_Left;
	NRF_I2S->CONFIG.FORMAT = I2S_CONFIG_FORMAT_FORMAT_I2S;
	NRF_I2S->CONFIG.CHANNELS = I2S_CONFIG_CHANNELS_CHANNELS_Stereo;

	NRF_I2S->RXD.PTR = (uint32_t)rx[0];
	NRF_I2S->RXTXD.MAXCNT = BLOCK_WORDS;
	next_buf = 1;

	IRQ_CONNECT(I2S_IRQn, 2, i2s_isr, NULL, 0);
	NRF_I2S->EVENTS_RXPTRUPD = 0;
	NRF_I2S->INTENSET = I2S_INTENSET_RXPTRUPD_Msk;
	irq_enable(I2S_IRQn);

	NRF_I2S->ENABLE = 1;
	ws_generator_start();
	NRF_I2S->TASKS_START = 1;
}

/*
 * The 32 MHz crystal is needed for an accurate audio rate: requested only while
 * capturing (the radio and USB drivers request it themselves when they need it).
 */
static struct onoff_client clock_client;

static void crystal(bool on)
{
	struct onoff_manager *mgr = z_nrf_clock_control_get_onoff(CLOCK_CONTROL_NRF_SUBSYS_HF);

	if (!on) {
		(void)onoff_cancel_or_release(mgr, &clock_client);
		return;
	}
	int result;

	sys_notify_init_spinwait(&clock_client.notify);
	if (onoff_request(mgr, &clock_client) < 0) {
		return;
	}
	for (int i = 0; i < 100 && sys_notify_fetch_result(&clock_client.notify, &result) == -EAGAIN; i++) {
		k_busy_wait(100);
	}
}

static void capture_start(void)
{
	crystal(true);
	irq_count = 0;
	ring_buf_reset(&pcm_ring);
	i2s_start();
}

static void capture_stop(void)
{
	irq_disable(I2S_IRQn);
	NRF_I2S->INTENCLR = I2S_INTENSET_RXPTRUPD_Msk;
	NRF_I2S->EVENTS_STOPPED = 0;
	NRF_I2S->TASKS_STOP = 1;
	for (int i = 0; i < 100 && !NRF_I2S->EVENTS_STOPPED; i++) {
		k_busy_wait(100);
	}
	NRF_PPI->CHENCLR = BIT(PPI_CH_COUNT) | BIT(PPI_CH_TOGGLE);
	NRF_TIMER2->TASKS_STOP = 1;
	NRF_GPIOTE->CONFIG[GPIOTE_SCK] = 0;
	NRF_GPIOTE->CONFIG[GPIOTE_WS] = 0;
	NRF_I2S->ENABLE = 0;
	NRF_I2S->EVENTS_RXPTRUPD = 0;
	NVIC_ClearPendingIRQ(I2S_IRQn);
	nrf_gpio_pin_clear(PIN_SCK);
	nrf_gpio_cfg_output(PIN_WS);
	nrf_gpio_pin_clear(PIN_WS);
	crystal(false);
}

#define UUID_SERVICE BT_UUID_128_ENCODE(0x73af9c72, 0x93fd, 0x4c1d, 0x9084, 0x67e9297d4ce6)
#define UUID_AUDIO BT_UUID_128_ENCODE(0x2c7a5e10, 0x6b1f, 0x4f0e, 0x9a43, 0x5d1c8e7b2a01)
#define UUID_CONTROL BT_UUID_128_ENCODE(0x2c7a5e10, 0x6b1f, 0x4f0e, 0x9a43, 0x5d1c8e7b2a02)
static struct bt_uuid_128 service_uuid = BT_UUID_INIT_128(UUID_SERVICE);
static struct bt_uuid_128 audio_uuid = BT_UUID_INIT_128(UUID_AUDIO);
static struct bt_uuid_128 control_uuid = BT_UUID_INIT_128(UUID_CONTROL);
#define UUID_LINK BT_UUID_128_ENCODE(0x2c7a5e10, 0x6b1f, 0x4f0e, 0x9a43, 0x5d1c8e7b2a03)
static struct bt_uuid_128 link_uuid = BT_UUID_INIT_128(UUID_LINK);
static struct bt_conn *current;
static volatile bool subscribed;

/* Radio settings actually in use (decided by the phone): interval in 1.25 ms
 * units, skipped events allowed, supervision timeout in 10 ms units. */
static volatile uint16_t link_interval, link_latency, link_timeout;

static void param_updated(struct bt_conn *conn, uint16_t interval, uint16_t latency, uint16_t timeout)
{
	link_interval = interval;
	link_latency = latency;
	link_timeout = timeout;
}

static ssize_t link_read(struct bt_conn *conn, const struct bt_gatt_attr *attr, void *buf,
			 uint16_t len, uint16_t offset)
{
	uint8_t value[6];

	sys_put_le16(link_interval, value);
	sys_put_le16(link_latency, value + 2);
	sys_put_le16(link_timeout, value + 4);
	return bt_gatt_attr_read(conn, attr, buf, len, offset, value, sizeof(value));
}

/* Explicit writes only: a restored subscription must not start the flow. */
static ssize_t ccc_write(struct bt_conn *conn, const struct bt_gatt_attr *attr, uint16_t value)
{
	k_mutex_lock(&lock, K_FOREVER);
	subscribed = value == BT_GATT_CCC_NOTIFY;
	cursor = acked_next; /* resend everything not acknowledged */
	status_changed = true;
	k_mutex_unlock(&lock);
	k_sem_give(&send_work);
	return sizeof(value);
}

static ssize_t control_write(struct bt_conn *conn, const struct bt_gatt_attr *attr,
			     const void *buf, uint16_t len, uint16_t offset, uint8_t flags)
{
	const uint8_t *p = buf;

	if (offset || len != 9) {
		return BT_GATT_ERR(BT_ATT_ERR_INVALID_ATTRIBUTE_LEN);
	}
	uint32_t s = sys_get_le32(p + 1), seq = sys_get_le32(p + 5);

	k_mutex_lock(&lock, K_FOREVER);
	if (p[0] == 5) {
		status_changed = true;
		k_sem_give(&send_work);
	}
	if (p[0] == 8) {
		/* same scale as the app: displayed dB = dBFS + 102 */
		gate_fixed_cdb = s ? ((int32_t)CLAMP(s, 20, 80) - 102) * 100 : 0;
	}
	if (p[0] == 7) {
		/* tenths of a second -> 19.84 ms frames */
		gate_min_frames = MIN(MIN(s, 100) * 1000 / 198, GATE_MIN_FRAMES_HIGHEST); /* 60 -> 303 */
	} else if (p[0] == 6) {
		gate_margin_cdb = CLAMP(MIN(s, 100) * 100, GATE_ON_LOWEST_CDB, GATE_ON_HIGHEST_CDB);
	} else if (p[0] == 5) {
		viewing_level = s != 0;
	} else if (p[0] == 4) {
		gating = s != 0;
	} else if (p[0] == 1 || p[0] == 2) {
		request = p[0];
		request_session = s;
	} else if (p[0] == 3 && seq < next_seq && store_ack(s, seq)) {
		acked_next = MAX(acked_next, seq + 1);
	}
	k_mutex_unlock(&lock);
	k_sem_give(&pcm_ready);
	return len;
}

static struct _bt_gatt_ccc audio_ccc = BT_GATT_CCC_INITIALIZER(NULL, ccc_write, NULL);

BT_GATT_SERVICE_DEFINE(audio_svc,
	BT_GATT_PRIMARY_SERVICE(&service_uuid),
	BT_GATT_CHARACTERISTIC(&audio_uuid.uuid, BT_GATT_CHRC_NOTIFY, BT_GATT_PERM_NONE,
			       NULL, NULL, NULL),
	BT_GATT_CCC_MANAGED(&audio_ccc, BT_GATT_PERM_READ_ENCRYPT | BT_GATT_PERM_WRITE_ENCRYPT),
	BT_GATT_CHARACTERISTIC(&control_uuid.uuid, BT_GATT_CHRC_WRITE,
			       BT_GATT_PERM_WRITE_ENCRYPT, NULL, control_write, NULL),
	BT_GATT_CHARACTERISTIC(&link_uuid.uuid, BT_GATT_CHRC_READ,
			       BT_GATT_PERM_READ_ENCRYPT, link_read, NULL, NULL),
);

/* Uptime (ms) until which a new pairing is accepted; 0 = closed. */
static volatile int64_t pairing_until;

static enum bt_security_err pairing_accept(struct bt_conn *conn,
					   const struct bt_conn_pairing_feat *const feat)
{
	return k_uptime_get() < pairing_until ? BT_SECURITY_ERR_SUCCESS
					      : BT_SECURITY_ERR_PAIR_NOT_ALLOWED;
}

static struct bt_conn_auth_cb auth_cb = {.pairing_accept = pairing_accept};

static void connected(struct bt_conn *conn, uint8_t err)
{
	if (!err) {
		k_mutex_lock(&lock, K_FOREVER);
		current = bt_conn_ref(conn);
		k_mutex_unlock(&lock);
		/*
		 * 30-45 ms; with nothing to send the board may skip 30 events (about
		 * 1 s asleep). Data does not wait: the board answers the next event.
		 * Within Apple's QA1931 limits: 45 ms x 31 = 1.4 s, timeout 6 s.
		 */
		struct bt_conn_info info;

		if (!bt_conn_get_info(conn, &info)) {
			link_interval = info.le.interval;
			link_latency = info.le.latency;
			link_timeout = info.le.timeout;
		}
		bt_conn_le_param_update(conn, BT_LE_CONN_PARAM(24, 36, 30, 600));
	}
}

static void disconnected(struct bt_conn *conn, uint8_t reason)
{
	k_mutex_lock(&lock, K_FOREVER);
	subscribed = false;
	viewing_level = false;
	if (current) {
		bt_conn_unref(current);
		current = NULL;
	}
	k_mutex_unlock(&lock);
}

BT_CONN_CB_DEFINE(conn_cb) = {.connected = connected, .disconnected = disconnected,
			      .le_param_updated = param_updated};

static const struct bt_data ad[] = {
	BT_DATA_BYTES(BT_DATA_FLAGS, (BT_LE_AD_GENERAL | BT_LE_AD_NO_BREDR)),
	BT_DATA_BYTES(BT_DATA_UUID128_ALL, UUID_SERVICE),
};
static const struct bt_data sd[] = {
	BT_DATA(BT_DATA_NAME_COMPLETE, CONFIG_BT_DEVICE_NAME, sizeof(CONFIG_BT_DEVICE_NAME) - 1),
};

static void sender(void)
{
	static uint8_t packet[MAX_NOTIFY];
	int64_t last_send = 0;
	k_timeout_t nap = K_FOREVER;

	while (1) {
		k_sem_take(&send_work, nap);
		nap = K_FOREVER; /* nobody subscribed: woken by the subscription */
		while (1) {
			struct bt_conn *conn = NULL;
			uint32_t seq = 0, s = 0, index = 0;
			size_t len = 0;
			int count = 0;
			int64_t now = k_uptime_get();

			k_mutex_lock(&lock, K_FOREVER);
			if (subscribed && current && bt_conn_get_security(current) >= BT_SECURITY_L2) {
				conn = bt_conn_ref(current);
			}
			if (!conn) {
				k_mutex_unlock(&lock);
				break;
			}
			int cap = MIN(bt_gatt_get_mtu(conn) - 3, MAX_NOTIFY) - HEADER;

			cursor = MAX(cursor, acked_next);
			seq = cursor;
			int extra = viewing_level ? 3 : 0;

			cap -= extra;
			/* Live: gather a burst so the radio can sleep in between. */
			int batch_ms = viewing_level ? 80 : BATCH_MS;
			bool wait = recording && next_seq - cursor < (viewing_level ? 3 : BATCH_FRAMES) &&
				    now - last_send < batch_ms;
			int heartbeat_ms = viewing_level ? HEARTBEAT_VIEWING_MS : HEARTBEAT_MS;

			if (!wait && cap >= 1 + STORE_MAX_FRAME) {
				count = store_read(&seq, &s, &index, packet + HEADER + extra, cap, &len);
			}
			if (count <= 0 && !status_changed && now - last_send < heartbeat_ms) {
				int64_t due = last_send + (wait && next_seq != cursor ? batch_ms : heartbeat_ms) - now;

				nap = K_MSEC(MAX(due, 10));
				k_mutex_unlock(&lock);
				bt_conn_unref(conn);
				break;
			}
			if (count <= 0) { /* heartbeat */
				count = 0;
				len = 0;
				s = session;
				seq = cursor;
				index = frame_index;
			}
			status_changed = false;
			sys_put_le32(s, packet);
			sys_put_le32(seq, packet + 4);
			sys_put_le32(index, packet + 8);
			packet[12] = (recording ? FLAG_RECORDING : 0) | (full ? FLAG_FULL : 0) |
				     (store_flash_errors() ? FLAG_FLASH_ERROR : 0) |
				     (usb_powered ? FLAG_USB : 0) | (charging ? FLAG_CHARGING : 0) |
				     (recording && (gate_open || !gating) ? FLAG_GATE_OPEN : 0) |
				     (gating ? FLAG_GATING : 0);
			if (extra) {
				packet[12] |= 128;
				packet[HEADER] = CLAMP(-level_peak / 100, 0, 255);
				packet[HEADER + 1] = CLAMP(-sound_gate.floor / 100, 0, 255);
				packet[HEADER + 2] = CLAMP(-sound_gate.threshold / 100, 0, 255);
				level_peak = -12000;
			}
			packet[13] = count;
			sys_put_le16(last_encode_us, packet + 14);
			sys_put_le16(MIN(dropped, UINT16_MAX), packet + 16);
			sys_put_le16(MIN(misaligned, UINT16_MAX), packet + 18);
			sys_put_le32(next_seq - acked_next, packet + 20);
			uint32_t expected_cursor = cursor;

			k_mutex_unlock(&lock);
			/* May block for a radio buffer: never under the lock. */
			int err = bt_gatt_notify(conn, &audio_svc.attrs[2], packet, HEADER + extra + len);

			bt_conn_unref(conn);
			if (err) {
				k_msleep(10);
				nap = K_MSEC(20); /* radio busy: try again soon */
				break;
			}
			last_send = now;
			k_mutex_lock(&lock, K_FOREVER);
			if (count && cursor == expected_cursor) { /* not rewound meanwhile */
				cursor = seq + count;
			}
			k_mutex_unlock(&lock);
			if (!count) {
				nap = K_MSEC(viewing_level ? 80 : BATCH_MS);
				break;
			}
		}
	}
}
K_THREAD_DEFINE(sender_id, 3072, sender, NULL, NULL, NULL, 5, 0, 0);

static void spiller(void)
{
	while (1) {
		uint32_t block;
		const void *data;

		k_mutex_lock(&lock, K_FOREVER);
		bool work = store_spill_begin(&block, &data);

		k_mutex_unlock(&lock);
		if (!work) {
			k_sem_take(&spill_work, K_FOREVER);
			continue;
		}
		int err = device_is_ready(qspi) ? block_write(block, data) : -ENODEV;

		k_mutex_lock(&lock, K_FOREVER);
		store_spill_end(err);
		k_mutex_unlock(&lock);
		if (err) {
			k_msleep(500);
		}
	}
}
K_THREAD_DEFINE(spiller_id, 3072, spiller, NULL, NULL, NULL, 6, 0, 0);

/*
 * USB commands, by baud rate at port opening: 1200 UF2 disk, 4800 opens a
 * 2 minute pairing window, 2400 erases all bonds.
 */
static void check_usb_command(void)
{
	static uint32_t previous_dtr;
	uint32_t baud = 0, dtr = 0;

	if (uart_line_ctrl_get(cdc, UART_LINE_CTRL_BAUD_RATE, &baud) ||
	    uart_line_ctrl_get(cdc, UART_LINE_CTRL_DTR, &dtr)) {
		return;
	}
	bool opened = dtr && !previous_dtr;

	previous_dtr = dtr;
	if (baud == 1200) {
		NRF_POWER->GPREGRET = 0x57;
		NVIC_SystemReset();
	}
	if (opened && baud == 4800) {
		pairing_until = k_uptime_get() + 120000;
	}
	if (opened && baud == 2400) {
		bt_unpair(BT_ID_DEFAULT, BT_ADDR_LE_ANY);
		k_msleep(1500);
		sys_reboot(SYS_REBOOT_COLD);
	}
}

static OpusEncoder *const encoder = (OpusEncoder *)encoder_mem;

/* Encodes one kept frame; index is its capture position in the session. */
static void encode_frame(const int16_t *pcm, uint32_t index)
{
	static uint8_t opus[STORE_MAX_FRAME];
	uint32_t t0 = DWT->CYCCNT;
	int32_t n = opus_encode(encoder, pcm, FRAME, opus, sizeof(opus));

	last_encode_us = MIN((DWT->CYCCNT - t0) / 64, UINT16_MAX);
	k_mutex_lock(&lock, K_FOREVER);
	enum store_push r = n > 0 ? store_push(session, next_seq, index, opus, n) : STORE_BUSY;

	if (r == STORE_FULL) {
		full = true;
		recording = false; /* stop, never overwrite */
	} else {
		if (r != STORE_OK) {
			dropped++; /* seq still advances: the loss stays visible */
		}
		next_seq++;
	}
	k_mutex_unlock(&lock);
	k_sem_give(&send_work);
	k_sem_give(&spill_work);
}

/* One captured frame: through the gate, then encoded now or held in the delay line. */
static void take_frame(void)
{
	static int16_t pcm[FRAME];
	bool opened;

	ring_buf_get(&pcm_ring, (uint8_t *)pcm, sizeof(pcm));
	uint32_t index = frame_index++;
	/* Always run, so the noise floor is known when gating is switched on. */
	sound_gate.on_cdb = gate_margin_cdb;
	sound_gate.min_frames = gate_min_frames;
	sound_gate.fixed_cdb = gate_fixed_cdb;
	bool open = gate_process(&sound_gate, pcm, &opened);
	bool keep = open || !gating;

	gate_open = open;
	level_peak = MAX(level_peak, sound_gate.level); /* since the last report */
	if (opened && gating) {
		opus_encoder_ctl(encoder, OPUS_RESET_STATE); /* new episode after silence */
	}
	if (keep && !delay_line.count) {
		encode_frame(pcm, index);
		return;
	}
	if (keep) {
		preroll_keep(&delay_line, index);
	}
	/* Frames still owed to the encoder are never trimmed to the pre-roll length. */
	bool room = keep || sound_gate.candidate || preroll_owes(&delay_line);

	if (!preroll_push(&delay_line, index, pcm, room ? PREROLL_CAPACITY : PREROLL_FRAMES)) {
		dropped++;
	}
}

/* While audio is being kept, empties the delay line (faster than it fills). */
static bool drain_one(void)
{
	static int16_t pcm[FRAME];
	uint32_t index;

	if (full || (gating && !preroll_owes(&delay_line)) || !preroll_pop(&delay_line, &index, pcm)) {
		return false;
	}
	encode_frame(pcm, index);
	return true;
}

int main(void)
{
	bool capturing = false;

	gpio_pin_configure_dt(&led, GPIO_OUTPUT_INACTIVE);
	store_init(&flash_io);
	nrf_gpio_pin_clear(NRF_GPIO_PIN_MAP(0, 14));
	nrf_gpio_cfg_output(NRF_GPIO_PIN_MAP(0, 14));
	if (usb_enable(usb_status)) {
		return -1;
	}
	/* Each start-up step has a number, printed on USB if it fails. */
	int step = 1, err = opus_encoder_get_size(1) <= sizeof(encoder_mem) ? 0 : -ENOMEM;

	if (!err) { step = 2; err = opus_encoder_init(encoder, 16000, 1, OPUS_APPLICATION_VOIP); }
	if (!err) { step = 3; err = bt_conn_auth_cb_register(&auth_cb); }
	if (!err) { step = 4; err = bt_enable(NULL); }
	if (!err) { step = 5; err = settings_load(); }
	if (!err) { step = 6; err = bt_le_adv_start(BT_LE_ADV_CONN, ad, ARRAY_SIZE(ad), sd, ARRAY_SIZE(sd)); }
	while (err) { /* stay reachable over USB for reflashing */
		char text[40];
		int n = snprintk(text, sizeof(text), "BOOT step %d err %d\n", step, err);

		for (int i = 0; i < n; i++) {
			uart_poll_out(cdc, text[i]);
		}
		for (int i = 0; i < 10; i++) {
			check_usb_command();
			k_msleep(100);
		}
	}
	opus_encoder_ctl(encoder, OPUS_SET_BITRATE(24000));
	opus_encoder_ctl(encoder, OPUS_SET_VBR(1));
	opus_encoder_ctl(encoder, OPUS_SET_COMPLEXITY(1));
	opus_encoder_ctl(encoder, OPUS_SET_SIGNAL(OPUS_SIGNAL_VOICE));
	opus_encoder_ctl(encoder, OPUS_SET_LSB_DEPTH(16));
	opus_encoder_ctl(encoder, OPUS_SET_DTX(0));
	CoreDebug->DEMCR |= CoreDebug_DEMCR_TRCENA_Msk;
	DWT->CTRL |= DWT_CTRL_CYCCNTENA_Msk;

	int64_t usb_check = 0;

	while (1) {
		bool backlog_to_encode = capturing && delay_line.count && (!gating || preroll_owes(&delay_line));

		/*
		 * Capturing: woken by the audio interrupt. Idle on battery: woken by a
		 * command or by the USB cable (usb_status), else every 30 s for the
		 * battery. With a cable: 100 ms, for the USB commands and the charger.
		 */
		int idle_ms = capturing ? 50 : usb_powered ? 100 : 30000;

		if (ring_buf_size_get(&pcm_ring) < FRAME * 2 && !backlog_to_encode) {
			k_sem_take(&pcm_ready, K_MSEC(idle_ms));
		}
		k_mutex_lock(&lock, K_FOREVER);
		if (charging) {
			recording = false; /* never record on the charger */
		}
		if (request == 1 && !charging && !(recording && session == request_session)) {
			if (store_blocks_used() < STORE_BLOCKS - 8) {
				session = request_session;
				frame_index = 0;
				recording = true;
				full = false;
				opus_encoder_ctl(encoder, OPUS_RESET_STATE);
				gate_init(&sound_gate);
				preroll_reset(&delay_line);
				gate_open = false;
				if (capturing) {
					ring_buf_reset(&pcm_ring);
				}
			}
		} else if (request == 2) {
			recording = false;
		}
		request = 0;
		bool want = recording;

		k_mutex_unlock(&lock);
		if (want && !capturing) {
			capture_start();
			capturing = true;
		} else if (!want && capturing) {
			capture_stop();
			capturing = false;
			/* Audio captured before STOP is kept. */
			while (!full && ring_buf_size_get(&pcm_ring) >= FRAME * 2) {
				take_frame();
			}
			while (drain_one()) {
			}
			preroll_reset(&delay_line); /* silence left in the pre-roll is discarded */
			gate_open = false;
			ring_buf_reset(&pcm_ring);
			k_sem_give(&send_work);
		}
		/* One frame per pass: commands are served even if overloaded. */
		if (capturing && ring_buf_size_get(&pcm_ring) >= FRAME * 2) {
			take_frame();
		}
		if (capturing && drain_one() && delay_line.count > 8) {
			/* Catching up: let the radio and flash threads (lower priority) run. */
			k_msleep(1);
		}
		if (k_uptime_get() - usb_check >= 50) {
			usb_check = k_uptime_get();
			check_usb_command();
			power_poll();
			battery_poll();
			static int64_t link_said;
			uint32_t listening = 0;

			if (k_uptime_get() - link_said >= 1000 &&
			    !uart_line_ctrl_get(cdc, UART_LINE_CTRL_DTR, &listening) && listening) {
				char text[64];
				int n = snprintk(text, sizeof(text), "LINK connected=%d interval=%u latency=%u timeout=%u\n",
						 current != NULL, link_interval, link_latency, link_timeout);

				link_said = k_uptime_get();
				for (int i = 0; i < n; i++) {
					uart_poll_out(cdc, text[i]);
				}
			}
		}
		/* A change of state is reported at once instead of at the next heartbeat. */
		static uint32_t reported;
		uint32_t state = (session << 5) | (recording << 4) | (full << 3) | (gate_open << 2) |
				 (usb_powered << 1) | charging;

		if (state != reported) {
			reported = state;
			status_changed = true;
			k_sem_give(&send_work);
		}
	}
	return 0;
}
