# How it works

```
mic → sound gate → Opus → backlog (RAM, 2 MB flash) → encrypted BLE → iPhone → HTTPS → server
server: store → FireRedVAD → Whisper (Groq) → SQLite journal + daily Markdown → Day / Ask / external AI
```

## Firmware (`firmware/bracelet`)
- **Capture.** The microphone needs 64 clocks per sample frame; the nRF52840 I2S master only makes 48. The firmware runs I2S for the bit clock and generates word-select with TIMER2 + PPI + GPIOTE. 16129 Hz.
- **Sound gate** (`gate.c`). Detects sound, **not speech**. Reference = average over 8 s of each second's quietest level; threshold = reference + margin, optionally also above a fixed minimum; a sound must last a minimum time; 1 s pre-roll kept as ADPCM (`preroll.c`); 4 s hang time.
- **Encoding.** Opus, voice mode, 24 kbit/s, complexity 1, 320-sample frames.
- **Backlog** (`store.c`). Frames are freed only once the phone has written them to disk. Full means the microphone stops; nothing is overwritten. A reboot empties it.
- **Power.** Crystal only while capturing, event-driven threads, bursts, BLE latency 30. **No current measurement has been made.**

## BLE protocol
Service `73AF9C72-93FD-4C1D-9084-67E9297D4CE6`; audio notify `…2A01`, control write `…2A02`, link settings read `…2A03` (prefix `2C7A5E10-6B1F-4F0E-9A43-5D1C8E7B`), standard Battery service. Packet and command formats are documented at the top of `firmware/bracelet/src/main.c`. Contiguous sequence numbers with a jump in capture position mean skipped silence; a jump in sequence means loss.

Security: LE Secure Connections "Just Works" (no screen or keys, so the first pairing does not authenticate the peer), encryption required, two bonds, pairing only during a window opened over USB.

## Server
`server.py` (standard library) receives files; `worker.py` runs FireRedVAD without network access; `transcribe.py` sends only detected speech to Whisper and writes the journal; `ask_server.py` serves the agent (Claude with three read-only tools, citations checked), the Day views and the optional external AI access, in a systemd sandbox. Two separate keys: upload and read. Audio is never exposed to the AI endpoints.

## Optional parts
- **Activity journal** (`life/`, then `life.py`): a Mac export, read by Ask through small read-only tools. See [SMARTER.md](SMARTER.md).
- **Day** (`chapters.py`, `reconcile.py`): blocks for past days, linked to calls and matching items from the journal.
- **Web in Ask** (`websearch.py`): a separate run that sees the question only, never the journals.
- **Task queue** (`tasks.py`, `taskqueue/`): its own service user; the outside agent gets the request and a few short facts.
- **Deleting** (`deletion.py`): hidden content goes to a bin; audio files stay.
- **Music** (`spotify.py`, `songfilter.py`, and `MusicCut.swift` in the app) and **health checks** (`health.py`, `life/health_watch.py`).

