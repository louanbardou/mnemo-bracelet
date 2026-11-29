#!/bin/sh
# Installs the server side on a Linux machine with systemd (tested layout: Ubuntu 24.04).
# NOTE: this script has not been run on a fresh machine yet: read it before running.
# Usage: sudo ./install.sh <linux-user> [options]
# Without an option, only the base services are installed. Optional features, only when asked:
#   --overview    overview of past days, written at night (timer; uses the Groq key)
#   --health      health check every 5 minutes (timer), shown in the app and read by the computer's health watch
#   --life        folder /var/lib/mnemo-life (mode 700, owned by <linux-user>), which receives the activity journal
#                 exported from your computer. The export's SSH user must be <linux-user>.
#   --spotify     Spotify poller (needs your own Spotify app: see spotify.json below); implies --life
#   --songfilter  sets aside the lyrics transcribed while Spotify was playing; implies --spotify
#   --tasks       task outbox for your own agent (docs/TASKS_API.md)
# Running it again with options adds those features.
set -e
USAGE="usage: sudo ./install.sh <linux-user> [--overview] [--health] [--life] [--spotify] [--songfilter] [--tasks]"
USER_NAME= OVERVIEW= HEALTH= LIFE= SPOTIFY= SONGFILTER= TASKS=
for a in "$@"; do
  case $a in
    --overview) OVERVIEW=1;;
    --health) HEALTH=1;;
    --life) LIFE=1;;
    --spotify) SPOTIFY=1 LIFE=1;;
    --songfilter) SONGFILTER=1 SPOTIFY=1 LIFE=1;;
    --tasks) TASKS=1;;
    -*) echo "$USAGE"; exit 1;;
    *) [ -z "$USER_NAME" ] || { echo "$USAGE"; exit 1; }; USER_NAME=$a;;
  esac
done
[ -n "$USER_NAME" ] || { echo "$USAGE"; exit 1; }
APP=$(cd "$(dirname "$0")" && pwd)
DATA=/var/lib/bracelet
LIFE_DIR=/var/lib/mnemo-life
command -v ffmpeg >/dev/null || { echo "install ffmpeg first"; exit 1; }
install -d -m 700 -o "$USER_NAME" -g "$USER_NAME" $DATA
for k in token read_token; do
  [ -s $DATA/$k ] || (umask 077; python3 -c 'import secrets;print(secrets.token_urlsafe(32))' > $DATA/$k)
  chown "$USER_NAME" $DATA/$k; chmod 600 $DATA/$k
done
sudo -u "$USER_NAME" sh -c "cd '$APP/pipeline' && python3 -m venv venv \
  && ./venv/bin/pip install -q --upgrade pip \
  && ./venv/bin/pip install -q torch torchaudio --index-url https://download.pytorch.org/whl/cpu \
  && ./venv/bin/pip install -q -r ../requirements.txt \
  && ./venv/bin/python -c 'from huggingface_hub import snapshot_download as d; d(\"FireRedTeam/FireRedVAD\", local_dir=\"models/FireRedVAD\", allow_patterns=[\"VAD/*\",\"README.md\",\"LICENSE\"]); d(\"BAAI/bge-m3\", local_dir=\"models/bge-m3\", ignore_patterns=[\"onnx/*\",\"openvino/*\"])'"
# copies one unit file of systemd/ with the user and the code folder filled in
unit() {
  sed -e "s#__USER__#$USER_NAME#g" -e "s#__APP__#$APP#g" "$APP/systemd/$1" > "/etc/systemd/system/$1"
}
BASE="bracelet-web bracelet-worker bracelet-ask bracelet-transcribe"
for s in $BASE; do unit $s.service; done
systemctl daemon-reload
systemctl enable --now $BASE
echo
echo "Upload token (BRACELET_UPLOAD_TOKEN):  sudo cat $DATA/token"
echo "Read token   (BRACELET_READ_TOKEN):    sudo cat $DATA/read_token"
echo "Transcription stays OFF until you create $DATA/groq_key and $DATA/transcribe.json (see docs/BUILD.md)."

# ---- optional features: a failure here is reported and leaves the base install in place ----
install_service() {
  unit $1.service && systemctl daemon-reload && systemctl enable --now $1.service
}
install_timer() {
  unit $1.service && unit $1.timer && systemctl daemon-reload && systemctl enable --now $1.timer
}
install_life() {
  install -d -m 700 -o "$USER_NAME" -g "$USER_NAME" $LIFE_DIR
}
install_overview() {
  install -d -m 755 /etc/systemd/system/bracelet-overview.service.d \
    && install -m 644 "$APP/systemd/overview-life.conf" /etc/systemd/system/bracelet-overview.service.d/life.conf \
    && install_timer bracelet-overview
}
install_tasks() {
  bash "$APP/taskqueue/install.sh" "$USER_NAME" && systemctl restart bracelet-ask bracelet-web
}
optional() {
  name=$1; shift
  echo
  if "$@"; then echo "Optional feature installed: $name"
  else echo "WARNING: optional feature '$name' was not installed (see above). The base install is not affected."; fi
}
[ -z "$LIFE" ] || optional life install_life
[ -z "$SPOTIFY" ] || optional spotify install_service mnemo-spotify
[ -z "$SONGFILTER" ] || optional songfilter install_service mnemo-songfilter
[ -z "$OVERVIEW" ] || optional overview install_overview
[ -z "$TASKS" ] || optional tasks install_tasks
[ -z "$HEALTH" ] || optional health install_timer bracelet-health  # last: it watches the others
if [ -n "$LIFE" ]; then
  echo
  echo "Activity journal: in the settings of the export on your computer, the SSH user must be $USER_NAME"
  echo "(only that user can write $LIFE_DIR and read $DATA/health.json)."
  [ -n "$HEALTH" ] || [ -f /etc/systemd/system/bracelet-health.timer ] || \
    echo "Run again with --health, or the computer's health watch will report a missing server check."
fi
if [ -n "$SPOTIFY" ]; then
  echo
  echo "Spotify: create $LIFE_DIR/spotify.json (owner $USER_NAME, mode 600) with {\"client_id\": \"...\", \"client_secret\": \"...\"}"
  echo "of your own Spotify app (redirect URI http://127.0.0.1:8888/callback), then on your computer, with numpy installed:"
  echo "  python3 server/pipeline/agent/spotify.py auth $USER_NAME@<this-server>   (or set MNEMO_SSH)"
fi
