#!/bin/bash
# Install or update the task outbox, on the server, after server/install.sh:
#   sudo bash install.sh [linux-user]    (default: the user that runs bracelet-ask)
# Idempotent. Existing keys are kept. No key is ever printed.
# It (re)starts mnemo-tasks only; bracelet-ask and bracelet-web are left running.
set -euo pipefail
[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
SRC=$(cd "$(dirname "$0")" && pwd)
cd /  # the service users cannot enter every folder
USER_Q=mnemotasks
STATE=/var/lib/mnemo-tasks
CODE=/opt/mnemo-tasks
ASK_DATA=/var/lib/bracelet
ASK_USER=${1:-${ASK_USER:-$(systemctl show -p User --value bracelet-ask.service 2>/dev/null || true)}}
id -u "$ASK_USER" >/dev/null 2>&1 || { echo "usage: sudo bash install.sh <linux-user> (the one running the base services)"; exit 1; }
for f in queue_server.py mnemo-tasks.service tasks-isolation.conf; do
  [ -f "$SRC/$f" ] || { echo "missing $SRC/$f"; exit 1; }
done
[ -d "$ASK_DATA" ] || { echo "missing $ASK_DATA"; exit 1; }

id -u "$USER_Q" >/dev/null 2>&1 || useradd --system --user-group --no-create-home --home-dir "$STATE" --shell /usr/sbin/nologin "$USER_Q"
install -d -o root -g root -m 755 "$CODE"
install -o root -g root -m 644 "$SRC/queue_server.py" "$CODE/queue_server.py"
install -d -o "$USER_Q" -g "$USER_Q" -m 700 "$STATE"

# Keys are created by their owner, through a pipe: never on a command line, never on screen.
for name in muse_key publish_key; do
  runuser -u "$USER_Q" -- /bin/sh -c '
    umask 077
    [ -s "$1" ] || { python3 -I -c "import secrets; print(secrets.token_urlsafe(32))" > "$1.tmp" && mv "$1.tmp" "$1"; }
    chmod 600 "$1"' sh "$STATE/$name"
done
# The Ask service needs the publish key only. Root reads it; the Ask user writes its own copy, so that
# root never writes inside a folder another user controls.
runuser -u "$ASK_USER" -- /bin/sh -c 'umask 077; cat > "$1.tmp" && chmod 600 "$1.tmp" && mv "$1.tmp" "$1"' sh "$ASK_DATA/task_publish_key" < "$STATE/publish_key"

install -o root -g root -m 644 "$SRC/mnemo-tasks.service" /etc/systemd/system/mnemo-tasks.service
for unit in bracelet-ask bracelet-web; do
  install -d -o root -g root -m 755 "/etc/systemd/system/$unit.service.d"
  install -o root -g root -m 644 "$SRC/tasks-isolation.conf" "/etc/systemd/system/$unit.service.d/tasks.conf"
done
systemctl daemon-reload
systemctl enable mnemo-tasks.service >/dev/null
systemctl restart mnemo-tasks.service
sleep 1
systemctl is-active --quiet mnemo-tasks.service || { echo "mnemo-tasks did not start: journalctl -u mnemo-tasks"; exit 1; }
echo "mnemo-tasks is running on 127.0.0.1:3019."
echo "Agent key (read it yourself, in private, then give it to your agent): sudo cat $STATE/muse_key"
echo "Next: sudo systemctl restart bracelet-ask bracelet-web"
