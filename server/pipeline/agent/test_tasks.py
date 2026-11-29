#!/usr/bin/env python3
"""Tasks: acceptance, limits, retries, fallback, context validation, then end to end through the three
HTTP services with a fake claude binary. Synthetic journals; the real Claude is never called."""
import contextlib, io, json, os, sqlite3, sys, tempfile, threading, time, urllib.error, urllib.request, uuid
from http.server import ThreadingHTTPServer
from pathlib import Path
tmp = Path(tempfile.mkdtemp()); os.environ["DATA"] = str(tmp)
os.environ["LIFE_DB"] = str(tmp / "life.db"); os.environ["STATE"] = str(tmp / "queue")
HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parents[1]), str(HERE.parents[1] / "taskqueue")]
import agent, journal, life, tasks

# synthetic journals
db = journal.connect()
ms = journal.day_bounds("2026-11-28")[0] + 9 * 3_600_000
journal.add_conversation(db, [{"start_ms": ms, "end_ms": ms + 5000, "text": "la démo est jeudi", "lang": "fr"},
                              {"start_ms": ms + 8000, "end_ms": ms + 9000, "text": "peut-être", "lang": "fr", "uncertain": 1}])
other = sqlite3.connect(tmp / "life.db")
other.execute("CREATE TABLE items(id INTEGER PRIMARY KEY, source TEXT, kind TEXT, start_ms INTEGER, end_ms INTEGER, person TEXT, handle TEXT,"
              " thread TEXT, direction TEXT, title TEXT, text TEXT, extra TEXT)")
other.execute("INSERT INTO items(id,source,start_ms,text) VALUES(7,'calendar',?,'Demo, room B')", (ms,))
other.execute("INSERT INTO items(id,source,start_ms,text) VALUES(8,'contacts',NULL,'Alex')"); other.commit(); other.close()
assert life.available()

# context validation
ro = journal.connect(readonly=True)
token = "sk-" + "a1" * 20
raw = json.dumps({"context": [
    {"fact": "Demo in room B", "cite": "L7", "source": "invented", "time_paris": "1999-01-01 00:00"},
    {"fact": "Demo on Thursday", "cite": 1}, {"fact": "Maybe\n\n" + "y" * 500, "cite": "2"},
    {"fact": "not returned by a tool", "cite": "L99"}, {"fact": "no cite"}, {"fact": "bool", "cite": True},
    {"fact": "", "cite": 1}, "junk", {"fact": "list cite", "cite": [1]}, {"fact": "huge", "cite": "9" * 40},
    {"fact": "key " + token, "cite": "L8"}, {"fact": "Your verification code is 482913 " + "z" * 500, "cite": 1}],
    "uncertain": ["room not confirmed", 3, "", "password: hunter2secret"]})
context, doubts = tasks.validate("noise " + raw, {"L7", "L8", 1, 2}, ro)
assert context[0] == {"fact": "Demo in room B", "source": "calendar", "time_paris": "2026-11-28 09:00"}
assert context[1] == {"fact": "Demo on Thursday", "source": "recording", "time_paris": "2026-11-28 09:00"}
assert len(context) == 5 and len(context[2]["fact"]) == 300 and context[3]["source"] == "contacts" and context[3]["time_paris"] is None
assert token not in str(context) and "482913" not in str(context) and "hunter2secret" not in str(doubts)
assert doubts[0] == "Context entry 3 rests on an uncertain transcription." and "room not confirmed" in doubts
assert tasks.validate('{"context": [], "uncertain": []}', set(), ro) == ([], [])
many = json.dumps({"context": [{"fact": f"f{i}", "cite": 1} for i in range(25)], "uncertain": ["u"] * 9})
c, d = tasks.validate(many, {1}, ro); assert len(c) == 10 and len(d) == 5
assert tasks.validate(raw, {"L7"}, ro)[0] == context[:1]
for bad, code in (("not json", "bad_answer_format"), ('{"context": "x"}', "bad_answer_format"), ('{"x": 1}', "bad_answer_format"), (raw, "bad_context")):
    try:
        tasks.validate(bad, set(), ro); raise AssertionError(bad)
    except agent.AgentError as e:
        assert str(e) == code

# acceptance
uid = lambda: str(uuid.uuid4())
count = lambda: tasks.connect().execute("SELECT COUNT(*) FROM tasks").fetchone()[0]
get = lambda i: tasks.connect().execute("SELECT state,request,payload,attempts,next_try FROM tasks WHERE id=?", (i,)).fetchone()
T = 1_000_000.0
assert tasks.accept({"client_id": uid(), "request": "x"}, T) == (503, {"error": "tasks_not_configured"}) and count() == 0
(tmp / "task_publish_key").write_text("p" * 43 + "\n")
for bad in ({}, [], None, {"client_id": "no", "request": "x"}, {"client_id": 5, "request": "x"}, {"client_id": uid(), "request": ""},
            {"client_id": uid(), "request": "  "}, {"client_id": uid(), "request": "x" * 2001}, {"client_id": uid(), "request": 3},
            {"client_id": uid(), "request": "\ud800"}):
    assert tasks.accept(bad, T)[0] == 400, bad
client, verbatim = uid(), "  PRIVATE ask Alex\n about password: keepme123  "
code, first = tasks.accept({"client_id": client.upper(), "request": verbatim}, T)
assert code == 202 and first["status"] == "received" and get(first["id"])[1] == verbatim
assert tasks.accept({"client_id": client, "request": "something else"}, T) == (202, first) and count() == 1
tasks.BACKLOG = 2
assert tasks.accept({"client_id": uid(), "request": "x"}, T)[0] == 202
assert tasks.accept({"client_id": uid(), "request": "x"}, T) == (429, {"error": "too many pending tasks"}) and count() == 2
assert tasks.accept({"client_id": client, "request": "x"}, T) == (202, first)  # known ids are never refused
tasks.BACKLOG, tasks.DAILY = 100, 2
assert tasks.accept({"client_id": uid(), "request": "x"}, T) == (429, {"error": "daily limit reached"}) and count() == 2
assert tasks.accept({"client_id": uid(), "request": "x"}, T + 86401)[0] == 202
tasks.DAILY = 100


def reset():
    c = tasks.connect(); c.execute("DELETE FROM tasks"); c.close()


class Clock:
    t = T
    def __call__(self): return self.t


lock, clock, sent, calls = threading.Lock(), Clock(), [], []
def failing(request):
    assert lock.locked(); calls.append(request); raise agent.AgentError("claude_error: PRIVATE details")
def good(request):
    calls.append(request); return [{"fact": "f", "source": "mail", "time_paris": None}], []
def queue_answers(*codes):
    codes = list(codes)
    def send(message):
        sent.append(message); return codes.pop(0)
    return send

log = io.StringIO()
with contextlib.redirect_stdout(log):
    # enrichment keeps failing: three attempts with backoff, then the verbatim request leaves without context
    reset(); task = tasks.accept({"client_id": uid(), "request": verbatim}, T)[1]["id"]
    for attempt, delay in ((1, 60), (2, 300)):
        assert tasks.step(lock, clock, failing, queue_answers()) and get(task)[3:] == (attempt, clock.t + delay)
        assert not tasks.step(lock, clock, failing, queue_answers())  # not due yet
        clock.t += delay
    assert tasks.step(lock, clock, failing, queue_answers()) and len(calls) == 3
    assert json.loads(get(task)[2]) == {"context": [], "uncertain": [tasks.NO_CONTEXT]}
    # publishing is retried for as long as it takes, without new Claude runs
    for code in [0, 401, 429, 500] + [0] * 20:
        assert tasks.step(lock, clock, failing, queue_answers(code)) and get(task)[0] == "pending"
        clock.t = get(task)[4]
    assert tasks.step(lock, clock, failing, queue_answers(200)) and get(task)[:3] == ("published", None, None) and len(calls) == 3
    assert sent[-1] == {"id": task, "created": T, "request": verbatim, "context": [], "uncertain": [tasks.NO_CONTEXT]}
    assert not tasks.step(lock, clock, failing, queue_answers())

    # success; a context the queue refuses is dropped, never the request
    reset(); calls.clear(); task = tasks.accept({"client_id": uid(), "request": "PRIVATE two"}, clock.t)[1]["id"]
    assert tasks.step(lock, clock, good, queue_answers()) and tasks.step(lock, clock, good, queue_answers(400))
    clock.t += 5
    assert tasks.step(lock, clock, good, queue_answers(201)) and sent[-1]["context"] == [] and sent[-1]["request"] == "PRIVATE two"
    assert len(calls) == 1 and get(task)[0] == "published"

    # the process dies during each run: attempts are on disk, so it ends with the fallback
    reset(); calls.clear(); task = tasks.accept({"client_id": uid(), "request": "PRIVATE three"}, clock.t)[1]["id"]
    def dies(request):
        calls.append(request); raise KeyboardInterrupt
    for _ in range(3):
        try:
            tasks.step(lock, clock, dies, queue_answers())
        except KeyboardInterrupt:
            pass
    assert tasks.step(lock, clock, dies, queue_answers()) and len(calls) == 3 and not lock.locked()
    assert tasks.step(lock, clock, dies, queue_answers(201)) and sent[-1]["context"] == []
    # any unexpected error counts as an attempt too
    reset(); tasks.accept({"client_id": uid(), "request": "PRIVATE four"}, clock.t)
    def broken(request): raise sqlite3.OperationalError("PRIVATE")
    assert tasks.step(lock, clock, broken, queue_answers())
assert "PRIVATE" not in log.getvalue() and "claude_error" in log.getvalue()
reset()

# end to end: public server -> Ask service -> (fake claude) -> queue -> public server
fake = tmp / "fake-claude"
fake.write_text(f"""#!{sys.executable}
import json, sys
a = sys.argv[1:]
json.dump({{"argv": a, "stdin": sys.stdin.read()}}, open({str(tmp / "argv.json")!r}, "w"))
env = json.load(open(a[a.index("--mcp-config") + 1]))["mcpServers"]["journal"]["env"]
open(env["SEEN_FILE"], "w").write("L7\\n")
print(json.dumps({{"result": json.dumps({{"context": [{{"fact": "Room B", "cite": "L7"}}, {{"fact": "unseen", "cite": 1}}]}})}}))
""")
fake.chmod(0o755)
agent.CLAUDE = str(fake)
os.environ["CLAUDE_CODE_OAUTH_TOKEN"] = "fake"
READ, UPLOAD, MUSE, IA = "r" * 43, "u" * 43, "m" * 43, "i" * 43
(tmp / "read_token").write_text(READ); (tmp / "token").write_text(UPLOAD)
(tmp / "ia_password").write_text(IA); (tmp / "ia.json").write_text('{"enabled": true}')
(tmp / "queue").mkdir(); (tmp / "queue/muse_key").write_text(MUSE); (tmp / "queue/publish_key").write_text("p" * 43)

import ask_server, queue_server
def serve(handler):
    s = ThreadingHTTPServer(("127.0.0.1", 0), handler)
    threading.Thread(target=s.serve_forever, daemon=True).start()
    return f"http://127.0.0.1:{s.server_port}"
queue_url, ask_url = serve(queue_server.Handler), serve(ask_server.Handler)
os.environ["ASK_URL"], os.environ["QUEUE_URL"] = ask_url + "/ask", queue_url
tasks.QUEUE_URL = queue_url + "/internal/publish"
import server
server.Handler.log_message = lambda *a: None
queue_server.Handler.log_message = lambda *a: None
public = serve(server.Handler)

def call(path, key=None, body=None, method=None):
    headers = {"Authorization": "Bearer " + key} if key else {}
    try:
        with urllib.request.urlopen(urllib.request.Request(public + path, body, headers, method=method), timeout=20) as r:
            return r.status, r.read()
    except urllib.error.HTTPError as e:
        return e.code, e.read()

client = uid(); long = "é\U0001F600" * 1000
body = json.dumps({"client_id": client, "request": long}).encode()  # fully escaped: above the question limit
assert len(body) > 8192
for key in (None, MUSE, UPLOAD, IA, "p" * 43):
    assert call("/bracelet/api/task", key, body)[0] == 401
code, answer = call("/bracelet/api/task", READ, body); answer = json.loads(answer)
assert code == 202 and answer["status"] == "received" and call("/bracelet/api/task", READ, body)[0] == 202
assert call("/bracelet/api/task", READ, b"{}")[0] == 400 and call("/bracelet/api/task", READ, b"x" * 40_000)[0] == 413
assert call("/bracelet/api/task?id=" + answer["id"], READ)[0] != 200  # no status route
with contextlib.redirect_stdout(io.StringIO()):
    tasks.start(ask_server.busy)
    for _ in range(200):
        if get(answer["id"])[0] == "published":
            break
        time.sleep(0.1)
    assert get(answer["id"])[:3] == ("published", None, None)
    run = json.loads((tmp / "argv.json").read_text()); argv = run["argv"]
    assert run["stdin"] == long and argv[argv.index("--setting-sources") + 1] == "" and argv[argv.index("--tools") + 1] == ""
    assert "--strict-mcp-config" in argv and "LEAVE to that other agent" in argv[argv.index("--system-prompt") + 1]
    for key in (None, READ, UPLOAD, IA, "p" * 43):
        assert call("/mnemo/tasks/next", key)[0] == 401
    for path in ("/mnemo/tasks", "/mnemo/tasks/x/status", "/mnemo/tasks/../../internal/publish"):
        assert call(path, MUSE)[0] == 404
    for path in ("/internal/publish", "/mnemo/internal/publish", "/mnemo/tasks/next"):
        assert call(path, "p" * 43, b"{}")[0] in (404, 501)
    for path in ("/mnemo/ia/task", "/mnemo/ia/tasks/next", "/mnemo/ia/../task"):  # the external AI access reaches none of it
        assert call(path, IA)[0] in (401, 404) and call(path, IA, body)[0] == 404
    # the agent key opens nothing else
    for path in ("/bracelet/api/day", "/bracelet/api/history", "/bracelet/api/segments", "/mnemo/ia/days"):
        assert call(path, MUSE)[0] == 401
    assert call("/bracelet/api/ask", MUSE, b'{"question":"x"}')[0] == 401
    code, got = call("/mnemo/tasks/next", MUSE); got = json.loads(got)
    assert code == 200 and got["id"] == answer["id"] and got["request"] == long and got["uncertain"] == []
    assert got["context"] == [{"fact": "Room B", "source": "calendar", "time_paris": "2026-11-28 09:00"}]
    assert call("/mnemo/tasks/next", MUSE) == (204, b"")
print("OK: acceptance and limits, retries and fallback, nothing lost, context validation, end to end, key separation")
