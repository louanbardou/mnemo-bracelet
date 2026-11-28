#!/usr/bin/env python3
"""Offline checks: grouping, time mapping, filtering, idempotence, limits. No network."""
import os, tempfile, time, json
os.environ["DATA"] = tempfile.mkdtemp()
import journal, transcribe as t
journal.embed = lambda texts, kind: __import__("numpy").ones((len(texts), 4), "float32") / 2
db = t.database()
db.executescript("""CREATE TABLE segments(path TEXT PRIMARY KEY, start_ms INTEGER, status TEXT, processed_at REAL);
CREATE TABLE speech(path TEXT, a REAL, b REAL, start_ms INTEGER, end_ms INTEGER);""")
now = time.time(); base = int(now * 1000) - 600_000
def seg(path, start, regions, processed):
    db.execute("INSERT INTO segments VALUES(?,?,'vad_done',?)", (path, start, processed))
    for a, b, off in regions:
        db.execute("INSERT INTO speech VALUES(?,?,?,?,?)", (path, a, b, start + off, start + off + int((b - a) * 1000)))
    db.commit()
seg("d/one", base, [(0, 5, 0), (5, 12, 5_100)], now - 200)           # touching regions (0.1 s)
seg("d/two", base + 300_000, [(0, 4, 0)], now)                        # another conversation, fresh
assert t.enabled_since() is None and t.run_once(db) is None            # disabled without the config file
g = t.next_chunk(db, 0, now * 1000)
assert [r[0] for r in g] == ["d/one", "d/one"]                        # never joins conversations 4 min apart
seg("d/turn", base + 40_000, [(0, 3, 0)], now - 200)
assert len(t.next_chunk(db, 0, now * 1000)) == 2                      # another turn: another request
db.execute("DELETE FROM speech WHERE path='d/turn'"); db.commit()
assert t.next_chunk(db, base + 200_000, now * 1000) is None            # 4 s of fresh speech waits ...
assert t.next_chunk(db, base + 200_000, (now + 50) * 1000)             # ... until the conversation pauses
mapping = [(0.0, 5.0, g[0]), (5.5, 12.5, g[1])]
assert t.real_ms(mapping, 2.0) == base + 2000 and t.real_ms(mapping, 6.5) == base + 6_100
reply = {"language": "French", "segments": [
    {"start": 0.5, "end": 4.0, "text": " bonjour ", "no_speech_prob": 0.01, "avg_logprob": -0.2},
    {"start": 6.0, "end": 8.0, "text": "douteux", "no_speech_prob": 0.6, "avg_logprob": -0.3},
    {"start": 9.0, "end": 10.0, "text": "Merci d'avoir regardé", "no_speech_prob": 0.95, "avg_logprob": -1.4}]}
lines = t.sentences(reply, mapping)
assert [l["text"] for l in lines] == ["bonjour", "douteux"] and [l["uncertain"] for l in lines] == [False, True]
assert lines[0]["lang"] == "fr" and lines[1]["start_ms"] == base + 5_600
t.store(db, g, lines, 12)
assert [r[0] for r in t.waiting_regions(db, 0)] == ["d/two"]           # done regions are never sent twice
# speech 20 s after the first conversation joins it; the fresh one 4 min later does not
seg("d/three", base + 55_000, [(0, 3, 0)], now - 100)
t.store(db, t.next_chunk(db, 0, now * 1000), [{"start_ms": base + 55_000, "end_ms": base + 58_000, "text": "suite", "lang": "fr", "uncertain": False, "audio_path": "d/three"}], 10)
assert db.execute("SELECT COUNT(*) FROM conversations").fetchone()[0] == 1
t.write_day(db, journal.when(base)[:10]); t.write_day(db, journal.when(base)[:10])
md = (journal.DATA / "journal" / journal.when(base)[:4] / (journal.when(base)[:10] + ".md")).read_text()
assert md.count("bonjour") == 1 and "[incertain]" in md
db.execute("INSERT INTO groq_usage VALUES(?, 'audio', 6990)", (now,))
try:
    t.check_budget(db, 20); raise SystemExit("limit not enforced")
except t.Wait:
    pass
print("OK : regroupement, heures reelles, filtre, pas de doublon, journal, limites, desactive par defaut")
