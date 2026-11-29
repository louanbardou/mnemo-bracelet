# Build your own, step by step

Time depends mostly on soldering. Do the steps in order; each has a success check.

## 0. Get the code
```bash
git clone <this repository> mnemo && cd mnemo
./scripts/get-opus.sh          # official Opus, checksum verified
python3 -m venv venv && ./venv/bin/pip install -r tools/requirements.txt
brew install opus ffmpeg xcodegen
./scripts/test.sh              # host tests, no hardware needed
```

## 1. Solder the microphone → [HARDWARE.md](HARDWARE.md)

## 2. Firmware toolchain
Install **nRF Connect SDK v2.7.0** with `nrfutil` ([Nordic documentation](https://docs.nordicsemi.com/)). Initialise the SDK in `ncs/`.

> ⚠️ Flashing replaces whatever runs on the board. First back up: double-tap RESET and copy `CURRENT.UF2` from the `XIAO-SENSE` disk somewhere safe. The firmware also **writes to the 2 MB external flash** and this repository has no backup tool for it: do not run it on a board holding data you care about. Do not touch the bootloader.

## 3. Check the microphone first
```bash
cd ncs && nrfutil toolchain-manager launch --ncs-version v2.7.0 -- \
  west build -b xiao_ble/nrf52840/sense --pristine always -d ../build/mic_test ../firmware/mic_test
```
Double-tap RESET, copy `build/mic_test/zephyr/zephyr.uf2` to `XIAO-SENSE`, then `./venv/bin/python tools/live_mic.py`.
**Success:** the level goes up when you speak.

## 4. Mnemo firmware
```bash
cd ncs && nrfutil toolchain-manager launch --ncs-version v2.7.0 -- \
  west build -b xiao_ble/nrf52840/sense --pristine always -d ../build/bracelet ../firmware/bracelet
cd .. && ./venv/bin/python tools/flash.py build/bracelet/zephyr/zephyr.uf2 '"Bracelet"'
```
`flash.py` reboots the board by itself (no button) once it runs our firmware; the very first time, double-tap RESET. If it fails, run it again.

## 5. Server
On a Linux machine with `ffmpeg`, Python 3.12 and several GB of free disk and RAM (the search model alone is about 2 GB):
```bash
sudo ./server/install.sh <your-linux-user>
```
⚠️ This script has **not** been tested on a fresh machine. Read it first.

Services listen on **127.0.0.1 only**. Publish **HTTPS** to `127.0.0.1:3017` for the paths `/bracelet/` (and `/mnemo/` only if you want external AI access), with your reverse proxy of choice (Caddy, nginx, Cloudflare Tunnel…). Whatever terminates TLS can see the traffic.
Check: `curl -i https://YOUR-HOST/bracelet/api/segments` → **401**.

**Backups:** nothing backs up `/var/lib/bracelet`. Set that up yourself.

## 6. Transcription (Groq)
1. Create an API key in the Groq console; enable **Zero Data Retention** in Data Controls if you want it.
2. `sudo install -m 600 -o <user> /dev/stdin /var/lib/bracelet/groq_key` (paste the key, Ctrl-D).
3. Enable explicitly: `echo '{"enabled_since_ms": 0}' | sudo -u <user> tee /var/lib/bracelet/transcribe.json`
Without that file nothing is sent to Groq. Check the free-tier limits of **your** account; the code assumes 8 h of audio per day and 2 h per hour.

## 7. "Ask" tab (optional, Claude)
Install Claude Code on the server, then run `server/pipeline/agent/login.sh` there (it runs `claude setup-token` and stores the token without printing it). Check Anthropic's terms for your use: it relies on your own subscription, for your own personal use.

## 8. iPhone app
```bash
cd ios && cp Secrets.example.xcconfig Secrets.xcconfig   # fill in host, team id, bundle id, two tokens
xcodegen generate && open Bracelet.xcodeproj
```
Enable **Developer Mode** on the iPhone, select it in Xcode, Run. The two tokens end up inside your app build: never share the build.

## 9. Pair
1. In the app: Settings → Connect a bracelet → Search → `Bracelet-test`.
2. Board plugged into the computer over USB: `./venv/bin/python tools/ble_pairing.py open` (2-minute window).
3. In the app, accept the pairing request. At most 2 devices can be paired; `ble_pairing.py erase` clears them.

**Success:** Start recording, speak for a few sentences, and they appear in the **Day** tab a few minutes later.

## 10. Tune
Settings → Sound level: margin above the ambient level, optional minimum level, minimum sound duration. Compare with Settings → Efficiency (listening → sent → kept).

## 11. External AI access (optional, read it twice)
On the server: `mnemo-ia newpassword && mnemo-ia days 30`. The AI uses `https://YOUR-HOST/mnemo/ia/`, user `ia`, HTTP Basic. `mnemo-ia off` closes it. Anyone with the password can read the allowed period of your journal.

## 12. Optional features

Get the base working first. Then run the installer again with the options you want:

```bash
sudo ./server/install.sh <your-linux-user> [--overview] [--health] [--life] [--spotify] [--songfilter] [--tasks]
```

⚠️ Like the base install, these have **not** been tried on a fresh machine. A failing option only prints a warning.

| Option | What you get | What you still have to do |
|---|---|---|
| `--overview` | past days summed up in a few blocks, written at night | Groq key (step 6) |
| `--health` | checks every 5 minutes, shown in the app | nothing |
| `--life` | folder for your activity journal | set up the Mac export: [life/README.md](../life/README.md). Its SSH user must be the service user |
| `--spotify` | remembers what played and where | see below. Implies `--life` |
| `--songfilter` | moves lyrics heard during playback to a bin | implies `--spotify` |
| `--tasks` | the "M" box in Ask: a queue your own outside agent polls | [TASKS_API.md](TASKS_API.md) |

**Web search in Ask** needs no option: it uses the Claude setup of step 7.

**Spotify.** Create your own app in the Spotify developer dashboard with the redirect URI `http://127.0.0.1:8888/callback`. On the server, write `/var/lib/mnemo-life/spotify.json` (owner: the service user, mode 600) with `client_id` and `client_secret`. Then, on your computer (needs `numpy`): `python3 server/pipeline/agent/spotify.py auth <user>@<server>`.

**Know what the music filters do before turning them on.**
- The *song filter* assumes you rarely talk over music. It keeps lines that look like an appointment or a real conversation, and it can be wrong. Removed lines go to a bin.
- The *speaker music filter* in the app (off by default: Settings → Speaker music filter; it needs `--spotify`) **deletes the audio for good** while Spotify plays on anything other than the iPhone or AirPods, including whatever you say over it.

**Language and time zone.** Times assume Europe/Paris. Overview prompts and some notes and notifications are still in French.

**Task queue behind a proxy.** The lockout trusts the `CF-Connecting-IP` header. Without Cloudflare, make your proxy overwrite it. Never expose port 3019 directly.
