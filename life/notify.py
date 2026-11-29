"""Mac notifications for synchronisation problems, at most once per problem per day. Used by the export and by
health_watch.py. Problem codes are the server's (health.py), so the two never announce the same thing twice.
`display notification` sends no Apple event to another app; macOS files it under "Éditeur de script" and may hide
it there (notification settings, focus mode) while osascript still reports success."""
import datetime as dt, fcntl, json, os, re, subprocess
from pathlib import Path

SCRIPT = ("on run argv", "display notification (item 1 of argv) with title (item 2 of argv)", "end run")


def show(title, message, run=subprocess.run):
    """True if osascript accepted it. The texts travel as arguments, never as AppleScript source."""
    command = ["/usr/bin/osascript"]
    for line in SCRIPT:
        command += ["-e", line]
    try:
        return run([*command, message, title], capture_output=True, timeout=30).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def notify_once(folder, problems, today=None, send=show):
    """problems: [(code, message)]. One notification for those not yet announced today. Returns their codes."""
    today = today or dt.date.today().isoformat()
    folder = Path(folder)
    folder.mkdir(parents=True, exist_ok=True)
    with open(folder / "notified.lock", "w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        path = folder / "notified.json"
        try:
            known = {k: v for k, v in json.loads(path.read_text()).items() if v == today}
        except (OSError, ValueError, AttributeError):
            known = {}
        new = [(code, message) for code, message in problems if code not in known]
        if not new:
            return []
        text = " · ".join(message for _, message in new[:3]) + (f" (+{len(new) - 3})" if len(new) > 3 else "")
        if not send("Mnemo: sync", text[:240]):
            return []  # not marked: tried again next time
        known.update({code: today for code, _ in new})
        temporary = path.with_suffix(".tmp")
        temporary.write_text(json.dumps(known))
        os.replace(temporary, path)
        return [code for code, _ in new]


def export_failures(status):
    """[(code, message)] for an export status that is not ok. Same codes as server/pipeline/agent/health.py."""
    out = []
    if status.get("crashed"):
        out.append(("export_crashed", f"The Mac export crashed ({str(status['crashed'])[:40]})"))
    same = status.get("server_equals_mac") or {}
    if same.get("ok") is False:
        if not same.get("uploaded"):
            out.append(("export_upload", "The Mac export could not be sent to the server"))
        elif same.get("error"):
            out.append(("export_unverified", "The copy sent to the server could not be verified"))
        else:
            out.append(("export_mismatch", "The server copy differs from the Mac's"))
    bad = [re.sub(r"[^a-z_]", "", str(s))[:30] for s in status.get("failed_sources") or []]
    if bad:
        out.append(("export_sources", "Incomplete export: " + ", ".join(bad)))
    if status.get("status_upload_failed"):
        out.append(("export_status_upload", "The export result could not be sent to the server"))
    return out or [("export_failed", "The last Mac export failed")]
