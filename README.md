<p align="center"><img src="brand/mnemo-appicon-dark.png" width="140" alt="Mnemo"></p>

# Mnemo — build your own voice-journal bracelet

A DIY wearable that records speech, sends it to your iPhone and **your own server**, transcribes it, keeps a searchable daily journal and lets you ask questions about it.

```
XIAO nRF52840 + I2S mic  →  iPhone app  →  your Linux server  →  FireRedVAD → Whisper (Groq) → journal → Ask
```

## What you get
- **Firmware** (Zephyr / nRF Connect SDK 2.7.0): adjustable on-chip sound gate, Opus, encrypted BLE, offline backlog, own protocol (no third-party firmware).
- **iPhone app** (SwiftUI): Ask, Day, live sound level with threshold sliders, usage funnel.
- **Server** (Python, systemd): storage, speech detection, transcription, journal, search, agent, optional password-protected access for other AIs.

## Quick start
1. Buy the parts: **[docs/HARDWARE.md](docs/HARDWARE.md)** (exact references and wiring).
2. Follow **[docs/BUILD.md](docs/BUILD.md)**.
3. How it works: **[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md)**.

## Honest status
This is an early prototype built in a few days.

| Works on real hardware (author) | Not tested yet |
|---|---|
| mic capture, Opus, encrypted BLE to Mac and iPhone | **battery operation, battery life**, charging behaviour |
| app → server → transcription → journal | app in background / locked screen |
| offline backlog (from a Mac client) | offline backlog with the iPhone |
| sound gate (still being tuned) | latest power optimisations, end to end |
| | `server/install.sh` and this guide **on a fresh setup** |

Known issues: the gate passes long noises such as typing; Whisper can invent a word from a short noise; there is no "forget" button, no backup and no automatic retention yet. Parts of the code comments and a few app messages are in French. The Bluetooth device is still named `Bracelet-test`.

## Licence
Code: MIT (see `LICENSE`). The Mnemo name and logos are not included. Opus (BSD) is downloaded from Xiph.Org by `scripts/get-opus.sh`; FireRedVAD and bge-m3 are downloaded under their own licences.
