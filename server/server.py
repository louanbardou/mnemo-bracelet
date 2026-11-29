#!/usr/bin/env python3
"""Bracelet upload service (stdlib only). Listens on 127.0.0.1, behind the Cloudflare tunnel.

PUT /bracelet/api/segments/<name>.bseg   store one segment (idempotent), build a playable .ogg
GET /bracelet/api/segments                 list
GET /bracelet/api/files/<day>/<name>       download .bseg or .ogg
POST /bracelet/api/ask, /bracelet/api/task, /bracelet/api/delete  forwarded to the Ask service (read key)
GET /mnemo/tasks/next                      forwarded to the task queue (its own key)
Everything else requires "Authorization: Bearer <token>". No audio file is ever deleted or overwritten.
"""
import hashlib, hmac, json, os, re, shutil, sqlite3, struct, sys, time, urllib.error, urllib.request
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

DATA = Path(os.environ.get("DATA", "/var/lib/bracelet"))
TOKEN = (DATA / "token").read_text().strip()
PORT = int(os.environ.get("PORT", 3017))
ASK_URL = os.environ.get("ASK_URL", "http://127.0.0.1:3018/ask")
QUEUE_URL = os.environ.get("QUEUE_URL", "http://127.0.0.1:3019")
MAX_BODY = 8 * 1024 * 1024
MIN_FREE = int(os.environ.get("MIN_FREE", 5 * 1024 ** 3))  # full disk: refuse, the phone keeps its copy
NAME = re.compile(r"^rec_(\d{8})_\d{6}_\d{3}(_\d+)?\.bseg$")
FILE = re.compile(r"^/bracelet/api/files/(\d{8})/(rec_[0-9_a-f]+\.(bseg|ogg))$")


def parse_segment(b):
    """.bseg: 'BRAS', version 1, codec, u16, start ms u64; records: type u8, len u16, offset ms u32."""
    if len(b) < 16 or b[:4] != b"BRAS" or b[4] != 1:
        raise ValueError("bad header")
    info = {"start_ms": struct.unpack_from("<Q", b, 8)[0], "missing": 0, "last_offset_ms": 0}
    frames, i = [], 16
    while i + 7 <= len(b):
        kind, length, offset = struct.unpack_from("<BHI", b, i)
        body = b[i + 7:i + 7 + length]
        if len(body) < length:
            break
        info["last_offset_ms"] = max(info["last_offset_ms"], offset)
        if kind == 1:
            frames.append(body)
        elif kind == 2 and length == 4:
            info["missing"] += struct.unpack("<I", body)[0]
        i += 7 + length
    info["truncated"] = i != len(b)
    info["frames"] = len(frames)
    return info, frames


def _crc_table():
    out = []
    for n in range(256):
        r = n << 24
        for _ in range(8):
            r = ((r << 1) ^ 0x04C11DB7 if r & 0x80000000 else r << 1) & 0xFFFFFFFF
        out.append(r)
    return out


CRC = _crc_table()


def ogg_page(packets, granule, seq, flags):
    lacing, body = bytearray(), b"".join(packets)
    for p in packets:
        lacing += b"\xff" * (len(p) // 255) + bytes([len(p) % 255])
    page = bytearray(b"OggS" + struct.pack("<BBqIIIB", 0, flags, granule, 0x4F4D4931, seq, 0, len(lacing)) + lacing + body)
    crc = 0
    for byte in page:
        crc = ((crc << 8) & 0xFFFFFFFF) ^ CRC[(crc >> 24) ^ byte]
    page[22:26] = struct.pack("<I", crc)
    return bytes(page)


def ogg_opus(frames):
    """RFC 7845 stream. Each frame is 960 samples at 48 kHz; gaps are not padded."""
    head = b"OpusHead" + struct.pack("<BBHIhB", 1, 1, 312, 16000, 0, 0)
    tags = b"OpusTags" + struct.pack("<I", 8) + b"bracelet" + struct.pack("<I", 0)
    out = ogg_page([head], 0, 0, 2) + ogg_page([tags], 0, 1, 0 if frames else 4)
    granule = 0
    for n, start in enumerate(range(0, len(frames), 50)):
        chunk = frames[start:start + 50]
        granule += 960 * len(chunk)
        out += ogg_page(chunk, granule, n + 2, 4 if start + 50 >= len(frames) else 0)
    return out


def write_atomic(path, data):
    tmp = path.with_name("." + path.name + ".tmp-" + os.urandom(4).hex())
    with open(tmp, "wb") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    os.replace(tmp, path)
    fd = os.open(path.parent, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def store(name, body):
    info, frames = parse_segment(body)
    day = NAME.match(name).group(1)
    folder = DATA / "segments" / day
    folder.mkdir(parents=True, exist_ok=True)
    digest = hashlib.sha256(body).hexdigest()
    target = folder / name
    if target.exists() and target.read_bytes() != body:  # never overwrite different content
        target = folder / f"{target.stem}_{digest[:12]}.bseg"
    if not target.exists():
        write_atomic(target, body)
    if not target.with_suffix(".ogg").exists():
        write_atomic(target.with_suffix(".ogg"), ogg_opus([f for f in frames if 0 < len(f) <= 400]))
    return {"stored": f"{day}/{target.name}", "sha256": digest, **info}


def store_listening(items, now=None):
    """How long the microphone listened, per recording session (id = its start, Unix s), in frames of
    19.84 ms, silences included. Reports only ever grow a session."""
    now = now or time.time()
    rows = []
    for item in items:
        session, frames = int(item["session"]), int(item["frames"])
        if not (now - 40 * 86400 < session < now + 3600) or not 0 <= frames <= 40 * 86400 * 51:
            raise ValueError("implausible session")
        rows.append((session, frames))
    db = sqlite3.connect(DATA / "bracelet.db", timeout=30)
    try:
        with db:
            db.execute("CREATE TABLE IF NOT EXISTS listening(session INTEGER PRIMARY KEY, frames INTEGER NOT NULL)")
            db.executemany("INSERT INTO listening VALUES(?,?) ON CONFLICT(session) DO UPDATE SET frames=MAX(frames, excluded.frames)", rows)
    finally:
        db.close()
    return len(rows)


class Handler(BaseHTTPRequestHandler):
    server_version = "bracelet"
    sys_version = ""
    timeout = 60

    def reply(self, code, payload=None, data=None, kind="application/json"):
        if data is None:
            data = json.dumps(payload or {}).encode()
        self.send_response(code)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store, private")
        self.end_headers()
        self.wfile.write(data)

    def allowed(self):
        given = self.headers.get("Authorization", "").encode("latin-1", "replace")
        if hmac.compare_digest(given, b"Bearer " + TOKEN.encode()):
            return True
        self.close_connection = True
        self.reply(401, {"error": "unauthorized"})
        return False

    def forward(self, request):
        try:
            with urllib.request.urlopen(request, timeout=200) as r:
                return self.reply(r.status, data=r.read())
        except urllib.error.HTTPError as e:
            return self.reply(e.code, data=e.read())
        except OSError:
            return self.reply(503, {"error": "agent unavailable"})

    def external_ai(self):
        """Forward /mnemo/ia to the isolated service, which checks its own password."""
        headers = {"Authorization": self.headers.get("Authorization", ""),
                   "X-Client": self.headers.get("CF-Connecting-IP", "local")}
        request = urllib.request.Request(ASK_URL.rsplit("/", 1)[0] + self.path[len("/mnemo"):], headers=headers)
        try:
            response = urllib.request.urlopen(request, timeout=120)
        except urllib.error.HTTPError as e:
            response = e
        except OSError:
            return self.reply(503, {"error": "unavailable"})
        data = response.read()
        self.send_response(response.status)
        for name in ("Content-Type", "WWW-Authenticate", "X-Robots-Tag"):
            if response.headers.get(name):
                self.send_header(name, response.headers[name])
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store, private")
        self.end_headers()
        self.wfile.write(data)

    def task_queue(self):
        """Forward the one public queue route; the queue service checks its own key."""
        if self.path != "/mnemo/tasks/next":
            return self.reply(404, {"error": "not found"})
        request = urllib.request.Request(QUEUE_URL + self.path, headers={
            "Authorization": self.headers.get("Authorization", ""),
            "X-Client": self.headers.get("CF-Connecting-IP", "local")})
        try:
            with urllib.request.urlopen(request, timeout=30) as r:
                status, data = r.status, r.read()
        except urllib.error.HTTPError as e:
            status, data = e.code, e.read()
        except OSError:
            return self.reply(503, {"error": "unavailable"})
        if status == 204:
            self.send_response(204)
            self.send_header("Cache-Control", "no-store, private")
            return self.end_headers()
        self.reply(status, data=data)

    def do_GET(self):
        route = self.path.split("?")[0]
        if route == "/mnemo/ia" or route.startswith("/mnemo/ia/"):
            return self.external_ai()
        if route == "/mnemo/tasks" or route.startswith("/mnemo/tasks/"):
            return self.task_queue()
        if route in ("/bracelet/api/day", "/bracelet/api/conversation", "/bracelet/api/history", "/bracelet/api/health",
                     "/bracelet/api/music"):
            # journal views: the isolated service checks the read key
            return self.forward(urllib.request.Request(ASK_URL.rsplit("/", 1)[0] + self.path[len("/bracelet/api"):],
                                                       headers={"Authorization": self.headers.get("Authorization", "")}))
        if not self.allowed():
            return
        path = self.path.split("?")[0]
        if path == "/bracelet/api/segments":
            files = sorted((DATA / "segments").glob("*/*.bseg"))
            return self.reply(200, {"count": len(files), "segments": [
                {"path": f"{p.parent.name}/{p.name}", "bytes": p.stat().st_size} for p in files[-500:]]})
        m = FILE.match(path)
        if m:
            f = DATA / "segments" / m.group(1) / m.group(2)
            if f.is_file():
                return self.reply(200, data=f.read_bytes(), kind="audio/ogg" if m.group(3) == "ogg" else "application/octet-stream")
        self.reply(404, {"error": "not found"})

    def do_POST(self):
        """Forward questions, tasks and deletions to the isolated agent service, which checks its own read key."""
        self.close_connection = True
        limits = {"/bracelet/api/ask": 8192, "/bracelet/api/task": 32768, "/bracelet/api/delete": 8192}
        if self.path not in limits:
            return self.reply(404, {"error": "not found"})
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            return self.reply(411, {"error": "length required"})
        if not 2 <= length <= limits[self.path]:
            return self.reply(413, {"error": "bad size"})
        body = self.rfile.read(length)
        url = ASK_URL if self.path == "/bracelet/api/ask" else ASK_URL.rsplit("/", 1)[0] + self.path[len("/bracelet/api"):]
        return self.forward(urllib.request.Request(url, body, {"Authorization": self.headers.get("Authorization", ""),
                                                                   "Content-Type": "application/json"}))

    def do_PUT(self):
        if not self.allowed():
            return
        self.close_connection = True
        if self.path == "/bracelet/api/listening":
            try:
                length = int(self.headers.get("Content-Length", ""))
                assert 2 <= length <= 65536
                items = json.loads(self.rfile.read(length))["sessions"]
                assert isinstance(items, list) and len(items) <= 500
                return self.reply(200, {"stored": store_listening(items)})
            except (ValueError, KeyError, TypeError, AssertionError):
                return self.reply(400, {"error": "bad report"})
        prefix = "/bracelet/api/segments/"
        name = self.path[len(prefix):] if self.path.startswith(prefix) else ""
        if not NAME.match(name):
            return self.reply(404, {"error": "bad name"})
        try:
            length = int(self.headers.get("Content-Length", ""))
        except ValueError:
            return self.reply(411, {"error": "length required"})
        if not 16 <= length <= MAX_BODY:
            return self.reply(413, {"error": "bad size"})
        if shutil.disk_usage(DATA).free - length < MIN_FREE:
            return self.reply(507, {"error": "disk full"})
        body = self.rfile.read(length)
        if len(body) != length:
            return self.reply(400, {"error": "incomplete"})
        expected = self.headers.get("X-SHA256", "").lower()
        if expected != hashlib.sha256(body).hexdigest():
            return self.reply(422, {"error": "checksum mismatch"})
        try:
            self.reply(200, store(name, body))
        except ValueError as e:
            self.reply(400, {"error": str(e)})


if __name__ == "__main__":
    os.umask(0o077)
    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
