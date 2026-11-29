# life: the Mac activity journal

A set of Python scripts that copy parts of what a Mac knows about its user into one SQLite file (`life.db`) and, if you configure a server, send it there over SSH. The server side of Mnemo reads that file.

**Status:** this was only used on the author's Mac. It has not been tested on a fresh one. The install steps and the settings file below were written for publication and have not been run end to end. Apple and app vendors change their database formats without notice. Log lines, notifications and some stored labels are in French.

This file ends up holding private messages, yours and other people's. Read "Security" before installing, and check the law where you live about keeping other people's data.

## What it reads

Databases are opened read only (browser histories are first copied to a temporary folder).

| Source | From | Stored |
|---|---|---|
| `contacts` | Contacts databases, WhatsApp contacts | names, numbers, addresses, organisation, job title, nickname |
| `calls` | call history | number, name, direction, time, duration |
| `whatsapp`, `whatsapp_calls` | WhatsApp for Mac | message text and captions, chat and sender names, calls |
| `imessage` | `~/Library/Messages/chat.db` | iMessage and SMS text |
| `calendar` | Apple Calendar | events, places, descriptions, links, participants |
| `google_calendar` | optional: the secret iCal addresses listed in `gcal_urls.txt` in the data folder | events, fetched from Google |
| `reminders`, `notes` | Reminders, Notes (locked and deleted notes are skipped) | title, text, dates |
| `mail` | Mail's `.emlx` files | headers, body, attachment names |
| `safari`, `chrome` | browser history | address and page title |
| `mac_usage` | `knowledgeC.db` | apps, web domains, media titles, screen and notification activity |
| `claude_code` | `~/.claude/projects` | your messages and the replies; tool outputs and sub-agent exchanges are left out |
| `git` | repositories up to 4 folders below your home folder | your commits: message, author, file names (no diffs) |
| `obsidian` | the Markdown folder set in `vault`; not read if unset | text of the `*.md` files |
| `zoom` | `~/Documents/Zoom` (setting `zoom`) | text of the `*.txt` and `*.vtt` files |

The journal only accumulates: what disappears from the Mac stays in it.

## What it does not read

The code does not open the Photos library, the Keychain, browser cookie or password databases, key files, or message attachment files. Locked notes are skipped. Mail attachments are not stored, only their names. The `git` source lists folder names under your home folder to find repositories.

This does not mean the journal holds no secrets. A password written in a message, a mail or a note is copied unless `redact.py` recognises it. Masking is best effort.

Full Disk Access allows far more than the list above. The list describes what this code does, not what macOS would let it do.

## Security

`launcher.c` is a very small program placed in an app bundle, so that Full Disk Access is granted to that app and not to Terminal or Python. What it does:

- finds your home folder from the user database, not from the environment;
- builds a fixed environment (`HOME`, `PATH`, `LANG`);
- runs one interpreter on one script, both fixed at build time, with `-I -B`, adding the script's folder to the import path;
- passes no argument through, waits, and returns the exit code.

What it does **not** do: it checks no signature, hash, owner or permission of the script, of the modules next to it, of `config.json` or of the interpreter. **Whoever can change any of these gets the app's Full Disk Access at the next run, and whoever can change `config.json` can send your journal elsewhere.** The permission you grant in macOS is tied to the app, not to these files.

- The paths built into `launcher.c` by default are inside your home folder, where every program running as you can write. Do not use them with Full Disk Access unless you protect the files some other way. The steps below put the scripts and the settings in a root-owned folder instead.
- The interpreter must not be writable by your user either. Check with `ls -lL "$PY"` and the folders above it.
- A root-owned folder narrows the problem but does not close it. A run still uses files that your user can write: `ssh` (called by `rsync`) reads `~/.ssh/config`, which can name commands to execute, and `git` reads `~/.gitconfig` and the configuration of each repository found. The script disables hooks, fsmonitor, signature display, external diff and textconv on the `git` command line; other settings still apply and have not been audited. Expect such commands to run with the app's access.
- Any program of your user can start the app, which triggers an export.
- The result, `life.db` in the data folder, has mode 600. That protects it from other users, **not from other programs running as you**: they can read the copied data without Full Disk Access.
- On the server the file is not encrypted. Use a server you control.

## What a run does

1. Opens Mail, Messages, WhatsApp, Calendar, Notes and Reminders, hidden, if they are not running, and waits 1 to 4 minutes for them to sync. Apps are not closed.
2. Reads each source into `life.db`. One failing source does not stop the others.
3. If `ssh` is set: sends a snapshot with `rsync`, then compares counts and hashes on both sides (the server needs `python3`).
4. Writes `sync_status.json` (also sent to the server). When an upload run fails, shows a Mac notification.

Without an `ssh` destination there is no default server: the run says so and behaves like `--no-upload`.

## Settings

`config.json`, next to the scripts (start from `config.example.json`). Each setting can also be given as an environment variable, which wins over the file. **The launcher passes no variable through, so scheduled exports only use `config.json`.**

| Key | Variable | Default | Meaning |
|---|---|---|---|
| `ssh` | `MNEMO_SSH` | empty | SSH destination: host alias, host or `user@host`. Empty: nothing is sent |
| `remote_dir` | `MNEMO_REMOTE_DIR` | `/var/lib/mnemo-life` | folder on the server for `life.db` and `sync_status.json`; no spaces |
| `health_path` | `MNEMO_HEALTH_PATH` | `/var/lib/bracelet/health.json` | server health file read by `health_watch.py`; no spaces |
| `vault` | `MNEMO_VAULT` | empty | folder of Markdown notes (an Obsidian vault, for example). Empty: not read |
| `zoom` | `MNEMO_ZOOM` | `~/Documents/Zoom` | Zoom folder. Empty: not read |
| `git_authors` | `MNEMO_GIT_AUTHORS` | empty | regular expression (case ignored) on "author email", for commits to keep **in addition to** those matching the repository's configured `user.email` |
| `git_skip` | `MNEMO_GIT_SKIP` | `[]` | more folder names not searched for repositories (comma-separated in the variable) |

The data folder is `~/Library/Application Support/MnemoLife`. `LIFE_DIR` changes it for scripts you start yourself or through the health plist, not through the launcher. The scripts must stay in a folder whose path ends in `MnemoLife/app`: `health_watch.py` uses that to see whether an export is running.

## Setup

You need Python 3.9 (the version the tests were run with) and the C compiler of Xcode or the Command Line Tools (`xcode-select --install`). The `git` source uses the `git` of one of those two.

### 1. Server (skip to keep everything on the Mac)

- On the server: `python3`, `rsync`, and the folder, owned by the account you connect with: `sudo install -d -m 700 -o <user> /var/lib/mnemo-life`. Use the account that runs the Mnemo services, since the files are sent with mode 600.
- On the Mac: key-based SSH that works without a prompt (`BatchMode`). Accept the host key once by hand. The launcher passes no `SSH_AUTH_SOCK`, so do not rely on an ssh agent started in your shell.

### 2. Install the scripts

Run from this folder. Keep the same shell for the following steps.

```sh
APP="/Library/Application Support/MnemoLife/app"
DATA="$HOME/Library/Application Support/MnemoLife"
BUNDLE="/Applications/Mnemo Export.app"
PY=/Library/Developer/CommandLineTools/usr/bin/python3   # or /Applications/Xcode.app/Contents/Developer/usr/bin/python3

sudo install -d -m 755 "/Library/Application Support/MnemoLife" "$APP"
sudo install -m 644 export.py fingerprint.py freshen.py health_watch.py notify.py redact.py settings.py store.py verify.py "$APP/"
sudo install -m 644 config.example.json "$APP/config.json"
sudo nano "$APP/config.json"          # leave "ssh" empty for a first, local-only run
```

### 3. Build the app

```sh
mkdir -p build
cc -O2 -Wall -DMNEMO_PYTHON="\"$PY\"" -DMNEMO_SCRIPT="\"$APP/export.py\"" -o build/mnemo-export launcher.c
sudo mkdir -p "$BUNDLE/Contents/MacOS"
sudo install -m 755 build/mnemo-export "$BUNDLE/Contents/MacOS/mnemo-export"
sudo tee "$BUNDLE/Contents/Info.plist" >/dev/null <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.example.mnemo-export</string>
  <key>CFBundleExecutable</key><string>mnemo-export</string>
  <key>CFBundlePackageType</key><string>APPL</string>
</dict></plist>
EOF
sudo codesign --force --sign - "$BUNDLE"
```

### 4. Full Disk Access

System Settings → Privacy & Security → Full Disk Access → add `Mnemo Export.app`. Give it to this app only, not to Terminal or Python. Without it most sources fail. After rebuilding the app you may have to remove it from the list and add it again.

### 5. Schedule and first run

```sh
mkdir -p "$DATA" "$HOME/Library/LaunchAgents"
for name in life health; do
  sed -e "s|__LAUNCHER__|$BUNDLE/Contents/MacOS/mnemo-export|g" -e "s|__PYTHON__|$PY|g" \
      -e "s|__APP_DIR__|$APP|g" -e "s|__DATA_DIR__|$DATA|g" \
      com.example.mnemo-$name.plist > "$HOME/Library/LaunchAgents/com.example.mnemo-$name.plist"
done
launchctl bootstrap gui/$(id -u) "$HOME/Library/LaunchAgents/com.example.mnemo-life.plist"
launchctl kickstart gui/$(id -u)/com.example.mnemo-life
tail -f "$DATA/export.log"
```

The export is scheduled at 03:00, 18:00, 20:00 and 22:00. A sleeping Mac runs late. When the local run looks right, set `ssh` in `config.json` and start it again.

Optional, every 30 minutes, without Full Disk Access: `health_watch.py` notifies you of problems. With a server it reads `health_path`, written by `server/pipeline/agent/health.py`; if that check is not installed and running there, you are told so every day. Without a server it only looks at the last export on this Mac.

```sh
launchctl bootstrap gui/$(id -u) "$HOME/Library/LaunchAgents/com.example.mnemo-health.plist"
```

To change the labels, rename the two plist files and edit their `Label`.

### Remove

`launchctl bootout gui/$(id -u)/com.example.mnemo-life` (and `-health`), delete the two files in `~/Library/LaunchAgents`, the app, both `MnemoLife` folders, the Full Disk Access entry, and the copy on the server.

## Options

When you run `export.py` yourself it accepts `--no-upload`, `--only calls,whatsapp` and `--no-open`. The launcher passes none of them. Running it from a terminal needs Full Disk Access for that terminal, which this setup avoids.

## Tests

Synthetic data and temporary folders only:

```sh
python3 -B -m unittest test_export test_health_watch
```

One test compares the notification codes with `server/pipeline/agent/health.py`, so run them inside the repository.
