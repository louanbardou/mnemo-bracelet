#!/usr/bin/env python3
"""External AI access on a synthetic journal."""
import base64, datetime as dt, json, os, tempfile
os.environ["DATA"] = tempfile.mkdtemp()
import numpy as np, journal, transcribe, worker_schema, ia
journal.embed = lambda texts, kind: np.ones((len(texts), 4), np.float32) / 2
worker_schema.create(); db = transcribe.database()
def ms(day): return journal.day_bounds(day)[0] + 12 * 3_600_000
old = journal.add_conversation(db, [{"start_ms": ms("2026-01-05"), "end_ms": ms("2026-01-05") + 5000, "text": "vieille conversation sur le loyer", "lang": "fr", "audio_path": "secret/path"}])
new = journal.add_conversation(db, [{"start_ms": ms("2026-11-28"), "end_ms": ms("2026-11-28") + 5000, "text": "la démo est jeudi", "lang": "fr"}])
now = ms("2026-11-28") / 1000 + 3600
pw = "p" * 32
basic = "Basic " + base64.b64encode(f"ia:{pw}".encode()).decode()
call = lambda t, a=basic, c="1.1.1.1": ia.respond(t, a, c, now)
assert call("/")[0] == 404                                              # closed by default
(journal.DATA / "ia_password").write_text(pw)
(journal.DATA / "ia.json").write_text('{"enabled": true, "days": 0}')
assert call("/", "")[0] == 401 and call("/", "")[3][0][0] == "WWW-Authenticate"
assert call("/")[0] == 200 and b"whole journal" in call("/")[2] and call("/", "Bearer " + pw)[0] == 200
r = json.loads(call("/search?q=loyer")[2]); assert any("loyer" in x["text"] for x in r["results"]) and "notice" in r
body = call(f"/conversation?id={old}")[2]; assert b"loyer" in body and b"secret/path" not in body and b"audio" not in body
assert [d["date"] for d in json.loads(call("/days")[2])["days"]] == ["2026-01-05", "2026-11-28"]
assert call("/day?date=nope")[0] == 400 and call("/conversation?id=x")[0] == 400 and call("/zzz")[0] == 404
(journal.DATA / "ia.json").write_text('{"enabled": true, "days": 30}')     # period limit works on every route
assert call(f"/conversation?id={old}")[0] == 404 and call(f"/conversation?id={new}")[0] == 200
assert not any("loyer" in x["text"] for x in json.loads(call("/search?q=loyer&from=2020-01-01")[2])["results"])
assert json.loads(call("/day?date=2026-01-05")[2])["conversations"] == []
bad = "Basic " + base64.b64encode(b"ia:wrong").decode()
for _ in range(10): assert call("/", bad, "9.9.9.9")[0] == 401
assert call("/", basic, "9.9.9.9")[0] == 429 and call("/", basic, "2.2.2.2")[0] == 200  # only that address is locked
(journal.DATA / "ia.json").write_text('{"enabled": false}')
assert call("/")[0] == 404                                              # kill switch
log = db.execute("SELECT route, status, results FROM ia_log").fetchall()
assert ("auth", 401, 0) in log and len(log) > 10
assert b"loyer" not in str(log).encode()
print("OK : ferme par defaut, mot de passe, blocage, periode, pas d'audio, coupure, journal d'acces sans texte")
