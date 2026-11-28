#!/bin/sh
# Installs the server side on a Linux machine with systemd (tested layout: Ubuntu 24.04).
# NOTE: this script has not been run on a fresh machine yet: read it before running.
# Usage: sudo ./install.sh <linux-user>
set -e
USER_NAME=${1:?usage: sudo ./install.sh <linux-user>}
APP=$(cd "$(dirname "$0")" && pwd)
DATA=/var/lib/bracelet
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
for f in "$APP"/systemd/*.service; do
  sed -e "s#__USER__#$USER_NAME#g" -e "s#__APP__#$APP#g" "$f" > /etc/systemd/system/$(basename "$f")
done
systemctl daemon-reload
systemctl enable --now bracelet-web bracelet-worker bracelet-ask bracelet-transcribe
echo
echo "Upload token (BRACELET_UPLOAD_TOKEN):  sudo cat $DATA/token"
echo "Read token   (BRACELET_READ_TOKEN):    sudo cat $DATA/read_token"
echo "Transcription stays OFF until you create $DATA/groq_key and $DATA/transcribe.json (see docs/BUILD.md)."
