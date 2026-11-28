# Hardware

## Bill of materials

| # | Part | Exact reference used | Notes |
|---|---|---|---|
| 1 | **Seeed Studio XIAO nRF52840 Sense** | Seeed SKU **102010469** | Must be the **Sense** or at least a board with 2 MB QSPI flash. USB-C, LiPo charger. Only the Sense variant was tested. |
| 2 | **ICS-43434 I2S microphone module** | Generic module sold as **OVNSHVN**, chip marked **MRS179A**; pads SEL, LRCL, DOUT, BCLK, GND, 3V | Same pinout as Adafruit's ICS-43434 breakout (#6049). ⚠️ Suppliers report the ICS-43434 as **end of life / discontinued**: check availability. Other I2S microphones are **untested** with this firmware. |
| 3 | **LiPo battery 402020, 3.7 V, 120 mAh** | **RmtcBal 402020**, 21 × 20 × 4.3 mm, 2-pin connector (sold in pairs; use one) | ⚠️ The author did **not** verify that this cell has a protection circuit. Buy one with a documented protection circuit. Battery operation is **untested**. |
| 4 | Strap / enclosure | Tried: **Vancle** AirTag wristband (nylon, kids) | The full stack does **not** realistically fit. A rigid case is still to be designed. |
| 5 | Thin insulated wire, solder, soldering iron | | |
| 6 | USB-C **data** cable | | Charge-only cables will not work. |
| 7 | Multimeter | | To check for shorts before powering. |
| 8 | Optional: **Nordic Power Profiler Kit II** | | The only way to know your real battery life. |

You also need: a **Mac with Xcode** (to build the firmware and the app), an **iPhone with iOS 17+**, a **Linux server** reachable over HTTPS, and a **Groq** API key for transcription. A Claude subscription is optional (the "Ask" tab). A free Apple ID works but the app expires after 7 days.

## Wiring

| Microphone pad | XIAO pin |
|---|---|
| 3V | 3V3 |
| GND | GND |
| SEL | GND (left channel) |
| BCLK | D1 |
| LRCL | D2 |
| **DOUT** | **D4** |

```
 ICS-43434 module            XIAO nRF52840 Sense
   3V   ───────────────────  3V3
   GND  ──────────┬────────  GND
   SEL  ──────────┘
   BCLK ───────────────────  D1
   LRCL ───────────────────  D2
   DOUT ───────────────────  D4
```

Do not cover the sound port hole of the microphone.

## Check before powering
- Unplug USB (and disconnect the battery) before soldering or using resistance/continuity mode.
- Look for stray wire strands and solder bridges, especially around D1–D4.
- On a healthy module, **LRCL ↔ DOUT should read open** on the 200 Ω range. The author's first module read **67.8 Ω** (about the value of its "680" series resistor) and never produced sound; **replacing the module fixed it**.
- Nothing on VUSB.

## Battery safety
Connect it **only after** the microphone works over USB. Battery pads are on the back of the XIAO: check polarity against Seeed's documentation. The firmware leaves P0.13 untouched (50 mA charge current) and only ever drives P0.14 low. If the cell gets hot, swells or smells: stop.
