#!/usr/bin/env python3
"""Hourly funnel: clock time, audio received, speech kept."""
import os, tempfile
os.environ["DATA"] = tempfile.mkdtemp()
import journal, transcribe, views, worker_schema
worker_schema.create(); db = transcribe.database()
lo, _ = journal.day_bounds("2026-11-28")
H = 3_600_000
db.execute("INSERT INTO segments VALUES('a', ?, 60, 20, 'vad_done', 'v', NULL, 0)", (lo + 14 * H + 5000,))
db.execute("INSERT INTO segments VALUES('b', ?, 30, 0, 'vad_done', 'v', NULL, 0)", (lo + 14 * H + 900_000,))
db.execute("INSERT INTO speech VALUES('a', 0, 20, ?, ?, 1)", (lo + 14 * H + 5000, lo + 14 * H + 25000))
db.execute("INSERT INTO sent VALUES('a', 0, 0)"); db.commit()
v = views.day(db, "2026-11-28", now_ms=lo + 15 * H + 600_000)
h = {x["hour"]: x for x in v["hours"]}
assert h[14]["received_s"] == 90 and h[14]["transcribed_s"] == 20 and h[14]["elapsed_s"] == 3600
assert h[15]["elapsed_s"] == 600 and h[16]["elapsed_s"] == 0
for day, hours in (("2026-03-29", 23), ("2026-10-25", 25)):
    a, b = journal.day_bounds(day)
    assert round(sum(x["elapsed_s"] for x in views.day(db, day, now_ms=b + H)["hours"])) == hours * 3600
hist = views.history(db, now_ms=lo + 2 * 24 * H + 15 * H)["days"]
assert [d["date"] for d in hist] == ["2026-11-28", "2026-11-29", "2026-11-30"]  # empty days kept
assert hist[0]["received_s"] == 90 and hist[0]["speech_s"] == 20 and hist[0]["elapsed_s"] == 86400
assert hist[1]["received_s"] == 0 and hist[2]["elapsed_s"] == 15 * 3600
# funnel: a 20 min listening session from 14:00; both files fall inside it
db.execute("INSERT INTO listening VALUES(?, ?)", ((lo + 14 * H) // 1000, int(1200 * 1000 / views.FRAME_MS))); db.commit()
f = {x["hour"]: x for x in views.day(db, "2026-11-28", now_ms=lo + 15 * H)["hours"]}[14]
assert abs(f["listened_s"] - 1200) < 1 and f["sent_logged_s"] == 90 and f["kept_logged_s"] == 20
db.execute("INSERT INTO segments VALUES('early', ?, 50, 10, 'vad_done', 'v', NULL, 0)", (lo + 9 * H,)); db.commit()
d = views.history(db, now_ms=lo + 15 * H)["days"][0]
assert d["sent_logged_s"] == 90 and d["received_s"] == 140  # a file without listening time is not compared
db.execute("INSERT INTO listening VALUES(?, ?)", ((lo + 22 * H + 1800_000) // 1000, int(3600 * 1000 / views.FRAME_MS))); db.commit()
a = {x["hour"]: x for x in views.day(db, "2026-11-28", now_ms=lo + 24 * H)["hours"]}
assert abs(a[22]["listened_s"] - 1800) < 1 and abs(a[23]["listened_s"] - 1800) < 1  # split across hours
print("OK : entonnoir ecoute > envoye > garde")
print("OK : bilan par heure, heure en cours, jours de 23 et 25 h")
