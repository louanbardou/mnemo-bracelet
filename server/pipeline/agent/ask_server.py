#!/usr/bin/env python3
"""POST /ask {"question": "..."} on 127.0.0.1:3018. Read key distinct from the upload key.
One question at a time, daily cap to protect the subscription quota."""
import datetime as dt, hmac, json, os, threading, time
from urllib.parse import parse_qs, urlparse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import agent, ia, journal, transcribe, views

DAILY = int(os.environ.get("DAILY_LIMIT", 60))
busy, asked = threading.Lock(), []


def answer(question):
    result = agent.ask(question)
    return {**result, "sources": [{k: v for k, v in s.items() if k != "audio_path"} for s in result["sources"]]}


class Handler(BaseHTTPRequestHandler):
    server_version, sys_version, timeout = "bracelet", "", 30

    def reply(self, code, payload):
        data = json.dumps(payload, ensure_ascii=False).encode()
        self.send_response(code)
        self.send_header("Content-Type", "application/json; charset=utf-8")
        self.send_header("Content-Length", str(len(data)))
        self.send_header("Cache-Control", "no-store, private")
        self.end_headers()
        self.wfile.write(data)

    def allowed(self):
        key = (journal.DATA / "read_token").read_text().strip()
        given = self.headers.get("Authorization", "").encode("latin-1", "replace")
        if hmac.compare_digest(given, b"Bearer " + key.encode()):
            return True
        self.reply(401, {"error": "unauthorized"})
        return False

    def do_GET(self):
        if self.path == "/ia" or self.path.startswith(("/ia/", "/ia?")):
            # external AI access: its own password, never the app keys
            code, kind, body, extra = ia.respond(self.path[3:], self.headers.get("Authorization", ""),
                                                 self.headers.get("X-Client", "unknown"))
            self.send_response(code)
            for name, value in [("Content-Type", kind), ("Content-Length", str(len(body))),
                                ("Cache-Control", "no-store, private"), ("X-Robots-Tag", "noindex, nofollow"), *extra]:
                self.send_header(name, value)
            self.end_headers()
            return self.wfile.write(body)
        if not self.allowed():
            return
        url = urlparse(self.path)
        q = {k: v[0] for k, v in parse_qs(url.query).items()}
        try:
            db = journal.connect(readonly=True)
            if url.path == "/day":
                day = dt.date.fromisoformat(q.get("date") or dt.datetime.now(journal.PARIS).date().isoformat())
                return self.reply(200, views.day(db, day.isoformat()))
            if url.path == "/history":
                return self.reply(200, views.history(db, int(q.get("days", 90))))
            if url.path == "/conversation":
                result = views.conversation(db, int(q["id"]))
                return self.reply(200 if result else 404, result or {"error": "not found"})
        except (KeyError, ValueError):
            return self.reply(400, {"error": "bad request"})
        self.reply(404, {"error": "not found"})

    def do_POST(self):
        if not self.allowed():
            return
        try:
            length = int(self.headers.get("Content-Length", "0"))
            question = str(json.loads(self.rfile.read(min(length, 8192)))["question"]).strip()
            assert 0 < len(question) <= 2000
        except Exception:
            return self.reply(400, {"error": "bad request"})
        if self.path != "/ask":
            return self.reply(404, {"error": "not found"})
        if journal.connect(readonly=True).execute("SELECT COUNT(*) FROM utterances").fetchone()[0] == 0:
            return self.reply(200, {"answer": "The journal is empty: nothing has been transcribed yet.", "found": False, "sources": []})
        if not busy.acquire(blocking=False):
            return self.reply(429, {"error": "a question is already running"})
        try:
            now = time.time()
            asked[:] = [t for t in asked if now - t < 86400]
            if len(asked) >= DAILY:
                return self.reply(429, {"error": "daily limit reached"})
            asked.append(now)
            self.reply(200, answer(question))
        except agent.AgentError as e:
            code = str(e).split(":")[0]
            print("agent:", str(e)[:300], flush=True)  # never the question or the transcripts
            self.reply(503, {"error": code})
        finally:
            busy.release()

    def log_message(self, *args):
        pass


if __name__ == "__main__":
    os.umask(0o077)
    transcribe.database().close()  # creates the schema
    import worker_schema
    worker_schema.create()
    ThreadingHTTPServer(("127.0.0.1", int(os.environ.get("PORT", 3018))), Handler).serve_forever()
