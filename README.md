<p align="center"><img src="brand/mnemo-appicon-dark.png" width="130" alt="Mnemo"></p>

# Mnemo

**Basically, this is amazing.**

It's a tiny bracelet that remembers your conversations. You talk, and a few minutes later it's all there on your phone: written down, sorted by day, with little summaries. Then you can just *ask* it stuff.

And the best part: it's **your** bracelet, **your** app and **your** server. I built it as a side project, and you can build one too.

```
bracelet  →  iPhone  →  your server  →  speech detection  →  Whisper  →  journal
```

It's still a student project: rough in places, but it works and it's honestly so cool.

## What's inside
- **The bracelet**: a XIAO nRF52840 Sense + a small I2S mic. My own firmware: it skips silence (you can tune how much), compresses with Opus, sends over encrypted Bluetooth, and keeps the audio if your phone is out of range.
- **The app** (SwiftUI): your day in a few blocks, swipe to delete, a live sound level with sliders, a battery gauge, a little funnel showing how much you listen / send / keep, and an "Ask" tab.
- **Optional extras**: a Mac export that gives Ask your calendar, calls and messages; web search in Ask; a task queue for an outside agent; health alerts; and filters that drop music (Spotify) instead of treating it as a conversation.
- **The server** (Python): stores everything, finds the speech (FireRedVAD), transcribes it (Whisper on Groq), writes a daily journal and lets you search it. You can even let another AI read it with a password.

## Make it smarter
On its own it only knows what it heard. Add your calendar, calls, messages, mail and more and it can put names and context on it. **[What to export and how the model reads it →](docs/SMARTER.md)** (the guide) · **[The Mac export, ready to configure →](life/README.md)**

## Build yours
1. Get the parts → **[Hardware list + wiring](docs/HARDWARE.md)**
2. Follow the steps → **[Build guide](docs/BUILD.md)**
3. Curious how it works? → **[Architecture](docs/ARCHITECTURE.md)**

## Where it's at (being honest)
**Works for me**
- mic, compression, encrypted Bluetooth with Mac and iPhone
- iPhone → server → transcription → journal
- keeping audio while disconnected (tested from a Mac)
- the silence filter (still tweaking it)
- on my own setup: the Mac export, Day with calls and context, deleting, the speaker music filter

**Not tested yet**
- running on battery, and how long it lasts
- the app in the background / with the screen locked
- catching up after a disconnection with the iPhone
- my latest power-saving changes (no idea yet how much they save)
- the build guide, the server install script and the Mac export on a fresh machine (tell me where it breaks!)
- this cleaned copy as a whole: it builds and tests pass, but I don't run it myself

**Known quirks**
- typing and other long noises get through the silence filter
- Whisper sometimes invents a word out of a short noise
- deleting from Day hides content and keeps it in a bin; the audio files stay. No backup, no auto-delete yet
- the speaker music filter deletes audio for good, including anything said over the music
- some comments and app messages are still in French
- the bracelet still shows up as `Bracelet-test` over Bluetooth

## Licence
Code is MIT, do what you like with it. The Mnemo name and logo aren't included.

Opus, FireRedVAD and bge-m3 are downloaded separately and keep their own licences.
