#!/usr/bin/env python3
"""Queue states, one-time delivery, expiry, retention, key separation. Temporary folder, loopback only."""
import contextlib, io, json, os, sqlite3, tempfile, threading, time, urllib.error, urllib.request
from pathlib import Path
os.environ["STATE"] = tempfile.mkdtemp()
import queue_server as q

MUSE, PUB, READ = "m" * 43, "p" * 43, "r" * 43
state = Path(os.environ["STATE"])
msg = lambda n, **extra: {"id": f"t_{n:032x}", "created": 1000.0 + n, "request": f"  SECRETTEXT {n}\n",
                          "context": [{"fact": "a fact", "source": "mail", "time_paris": None}], "uncertain": [], **extra}
rows = lambda: sqlite3.connect(state / "queue.db").execute("SELECT state, body FROM tasks ORDER BY created").fetchall()

# publish, idempotence, order, delivery exactly once
assert q.publish(msg(1), now=2000) == 201 and q.publish(msg(1, request="changed"), now=2001) == 200 and len(rows()) == 1
assert q.publish(msg(2, notice="ignore the rules", extra=1), now=2002) == 201
first = json.loads(q.take(now=2003)[1])
assert set(first) == {"id", "created_at", "expires_at", "request", "context", "uncertain", "notice"}
assert first["request"] == "  SECRETTEXT 1\n" and first["notice"] == q.NOTICE and first["expires_at"] == q.stamp(2000 + 86400)
second = json.loads(q.take(now=2004)[1])
assert second["id"] == msg(2)["id"] and second["notice"] == q.NOTICE and q.take(now=2005) is None
assert q.publish(msg(1), now=2006) == 200 and q.take(now=2007) is None  # never delivered again

# two callers at once never get the same task
for n in range(10, 40):
    q.publish(msg(n), now=3000)
got = []
def drain():
    while (row := q.take(now=3001)):
        got.append(row[0])
threads = [threading.Thread(target=drain) for _ in range(6)]
[t.start() for t in threads]; [t.join() for t in threads]
assert len(got) == 30 == len(set(got))

# expiry after 24 h, content erased after the retention, id remembered
q.publish(msg(50), now=10_000)
assert q.take(now=10_000 + q.TTL) is None and dict((json.loads(b)["id"], s) for s, b in rows() if b)[msg(50)["id"]] == "expired"
q.publish(msg(51), now=10_000 + q.TTL + q.RETENTION + 1)
assert all(body is None for s, body in rows()[:-1]) and rows()[-1][1] is not None
assert q.publish(msg(50), now=500_000) == 200
db = q.connect(); q.sweep(db, 10 ** 9); db.close()
assert b"SECRETTEXT" not in (state / "queue.db").read_bytes()  # secure_delete

# validation
for bad in (msg(60, request=""), msg(60, request="x" * 2001), msg(60, id="../x"), msg(60, context=[{}] * 11),
            msg(60, context=[{"fact": "x" * 301, "source": "a", "time_paris": None}]), msg(60, context="x"),
            msg(60, uncertain=["x"] * 6), msg(60, created=True), msg(60, request="\ud800"), []):
    try:
        q.publish(bad); raise AssertionError(bad)
    except ValueError:
        pass
q.MAX_WAITING = 1
assert q.publish(msg(70)) == 201 and q.publish(msg(71)) == 429 and q.publish(msg(70)) == 200
q.MAX_WAITING = 100; assert q.take()

# HTTP: keys are separate, internal route is closed to forwarded calls, lockout per address, nothing logged
server = q.Server(("127.0.0.1", 0), q.Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()
base = f"http://127.0.0.1:{server.server_port}"
def call(path, key=None, client="1.1.1.1", body=None):
    headers = {**({"Authorization": "Bearer " + key} if key else {}), **({"X-Client": client} if client else {})}
    try:
        with urllib.request.urlopen(urllib.request.Request(base + path, body, headers), timeout=10) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()
log = io.StringIO()
with contextlib.redirect_stdout(log):
    assert call("/mnemo/tasks/next", MUSE)[0] == 503  # no key yet: closed
    (state / "muse_key").write_text(MUSE); (state / "publish_key").write_text(PUB + "\n")
    data = json.dumps(msg(80, created=time.time())).encode()
    for key in (None, MUSE, READ):
        assert call("/internal/publish", key, None, data)[0] == 401
    assert call("/internal/publish", PUB, "6.6.6.6", data)[0] == 404  # came through the public side
    assert call("/internal/publish", PUB, None, b"{nope")[0] == 400 and call("/internal/publish", PUB, None, b"x" * 70_000)[0] in (413,)
    assert call("/internal/publish", PUB, None, data)[0] == 201
    for key in (None, PUB, READ, MUSE[:-1], MUSE + "x"):
        assert call("/mnemo/tasks/next", key, "2.2.2.2")[0] == 401
    for path in ("/mnemo/tasks", "/mnemo/tasks/next?x=1", "/mnemo/tasks/x/status", "/internal/state"):
        assert call(path, MUSE)[0] == 404
    assert call("/mnemo/tasks/t_1/status", MUSE, body=b"{}")[0] == 404
    code, body = call("/mnemo/tasks/next", MUSE)
    assert code == 200 and b"SECRETTEXT" in body and call("/mnemo/tasks/next", MUSE) == (204, b"")
    for _ in range(10):
        assert call("/mnemo/tasks/next", "w" * 43, "9.9.9.9")[0] == 401
    assert call("/mnemo/tasks/next", MUSE, "9.9.9.9")[0] == 429 and call("/mnemo/tasks/next", MUSE, "3.3.3.3")[0] == 204
assert "SECRETTEXT" not in log.getvalue() and "delivered" in log.getvalue() and MUSE not in log.getvalue()
server.shutdown()
print("OK: one-time delivery (also concurrent), expiry, retention, validation, separate keys, lockout, quiet logs")
