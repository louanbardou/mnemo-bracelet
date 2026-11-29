#!/usr/bin/env python3
"""Spotify: remember what was playing and where, to set aside "conversations" that are really a song.
  spotify.py auth <ssh-host>   once, on your computer: sign in, then the token goes to the server
                               (the host may also come from MNEMO_SSH)
  spotify.py poll       on the server, in a loop: what is playing now, on which device
  spotify.py classify [YYYY-MM-DD]

A conversation is set aside only if its words match the lyrics of a track playing at the same moment on
something other than AirPods. The device alone is not enough: Spotify reports the phone or computer, not
the headphones plugged into it. Music inside AirPods is not heard by the bracelet, so it cannot match.
Nothing is deleted: verdicts go to their own table.

The poller also records `spans`: the intervals where playback is CONFIRMED, exact to Spotify's progress_ms, so that a
pause of a few seconds is a real hole. songfilter.py relies on them (never on `plays`, which merges over short gaps)."""
import base64, json, os, re, secrets, sqlite3, subprocess, sys, time, unicodedata, urllib.error, urllib.parse, urllib.request
from pathlib import Path
import journal

DIR = Path(os.environ.get("LIFE_DIR", "/var/lib/mnemo-life"))
CONFIG, DB = DIR / "spotify.json", DIR / "spotify.db"   # not life.db: the nightly export replaces that file
REDIRECT = "http://127.0.0.1:8888/callback"
SCOPES = "user-read-playback-state user-read-recently-played"
EVERY_S, GAP_MS, SLACK_MS = 2, 60_000, 20_000
JITTER_MS = 2000      # progress and clock may disagree this much and still count as uninterrupted
MISSED_MS = 12_000    # two readings further apart: only an exact progress match proves anything between them
SLOW_S = 4            # a reading that took longer cannot be dated well enough: skipped
MUSIC, POSSIBLE, MIN_WORDS = 0.8, 0.35, 8
MIN_DISTINCT, MAX_OTHER_RUN = 6, 5  # different lyric sequences needed; longest run of other words tolerated

LYRICS_SCHEMA = """
CREATE TABLE IF NOT EXISTS lyrics(track_id TEXT PRIMARY KEY, text TEXT, at REAL);
"""
# spans and observed are new tables: an existing database is upgraded by creating them, nothing is rewritten
SCHEMA = LYRICS_SCHEMA + """
CREATE TABLE IF NOT EXISTS spans(id INTEGER PRIMARY KEY, track_id TEXT NOT NULL, track TEXT, artists TEXT,
  duration_s INTEGER, device TEXT, device_type TEXT, start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL);
CREATE INDEX IF NOT EXISTS spans_time ON spans(end_ms);
CREATE TABLE IF NOT EXISTS observed(id INTEGER PRIMARY KEY CHECK(id=1), at_ms INTEGER NOT NULL, playing INTEGER NOT NULL,
  track_id TEXT, progress_ms INTEGER, duration_ms INTEGER, device TEXT, span_id INTEGER);
CREATE TABLE IF NOT EXISTS plays(id INTEGER PRIMARY KEY, track_id TEXT NOT NULL, track TEXT, artists TEXT, album TEXT,
  duration_s INTEGER, device TEXT, device_type TEXT, start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL, origin TEXT NOT NULL);
CREATE INDEX IF NOT EXISTS plays_time ON plays(start_ms);
CREATE TABLE IF NOT EXISTS verdicts(conversation_id INTEGER PRIMARY KEY, verdict TEXT NOT NULL, score REAL,
  track TEXT, artists TEXT, device TEXT, at REAL);
"""


def database(path=None):
    db = sqlite3.connect(path or DB, timeout=30)
    db.executescript("PRAGMA journal_mode=WAL;" + SCHEMA)
    return db


def request(url, data=None, headers=None, timeout=30):
    r = urllib.request.Request(url, urllib.parse.urlencode(data).encode() if data else None,
                               {"User-Agent": "mnemo-client", **(headers or {})})
    with urllib.request.urlopen(r, timeout=timeout) as reply:
        body = reply.read()
        return json.loads(body) if body else None


def token_call(config, data):
    basic = base64.b64encode(f"{config['client_id']}:{config['client_secret']}".encode()).decode()
    return request("https://accounts.spotify.com/api/token", data, {"Authorization": "Basic " + basic})


def auth(host):
    """Runs on your computer: opens Spotify's consent page and waits for its answer on this computer only.
    host: SSH name of the server, where $LIFE_DIR/spotify.json already holds the "client_id" and
    "client_secret" of your own Spotify app."""
    from http.server import BaseHTTPRequestHandler, HTTPServer
    config = json.loads(subprocess.run(["ssh", host, f"cat {CONFIG}"], check=True, capture_output=True, text=True).stdout)
    state, got = secrets.token_urlsafe(16), {}

    class Back(BaseHTTPRequestHandler):
        def do_GET(self):
            q = urllib.parse.parse_qs(urllib.parse.urlparse(self.path).query)
            if q.get("state") == [state]:
                got.update({k: v[0] for k, v in q.items()})
            self.send_response(200)
            self.send_header("Content-Type", "text/plain; charset=utf-8")
            self.end_headers()
            self.wfile.write("C'est fait, tu peux fermer cette page.".encode() if "code" in got else b"Refused.")

        def log_message(self, *a):
            pass
    server = HTTPServer(("127.0.0.1", 8888), Back)
    url = "https://accounts.spotify.com/authorize?" + urllib.parse.urlencode(
        {"client_id": config["client_id"], "response_type": "code", "redirect_uri": REDIRECT, "scope": SCOPES, "state": state})
    print("Ouvre :", url, flush=True)
    subprocess.run(["open", url])
    server.timeout = 5
    end = time.time() + 600
    while not got and time.time() < end:
        server.handle_request()
    if "code" not in got:
        sys.exit("pas d'autorisation : " + got.get("error", "délai dépassé"))
    reply = token_call(config, {"grant_type": "authorization_code", "code": got["code"], "redirect_uri": REDIRECT})
    config["refresh_token"] = reply["refresh_token"]
    subprocess.run(["ssh", host, f"umask 077; cat > {CONFIG}"], input=json.dumps(config), check=True, text=True)
    print("Spotify connecté.")


class Client:
    def __init__(self):
        self.access, self.until = None, 0

    def token(self):
        if time.time() > self.until:
            config = json.loads(CONFIG.read_text())
            reply = token_call(config, {"grant_type": "refresh_token", "refresh_token": config["refresh_token"]})
            self.access, self.until = reply["access_token"], time.time() + reply.get("expires_in", 3600) - 60
            if reply.get("refresh_token"):
                CONFIG.write_text(json.dumps({**config, "refresh_token": reply["refresh_token"]}))
        return self.access

    def get(self, path, timeout=30):
        headers = {"Authorization": "Bearer " + self.token()}
        return request("https://api.spotify.com/v1" + path, headers=headers, timeout=timeout)

    def player(self):
        """(state, time of the reading in ms). The time is the middle of the request; (…, None) if it was too slow."""
        self.token()  # a token refresh must not count in the request's duration
        before = time.time()
        state = self.get("/me/player", timeout=10)
        after = time.time()
        return state, int((before + after) * 500) if after - before <= SLOW_S else None


def follow(db, state, now_ms):
    """Turn successive readings of /me/player into confirmed playing intervals (`spans`).
    Only what the readings and progress_ms prove is claimed; in case of doubt there is a hole."""
    state = state or {}  # 204: nothing is playing
    item, device = state.get("item") or {}, state.get("device") or {}
    track, name, progress = item.get("id"), device.get("name"), state.get("progress_ms")
    playing = bool(state.get("is_playing") and track and progress is not None)
    row = db.execute("SELECT at_ms,playing,track_id,progress_ms,duration_ms,device,span_id FROM observed WHERE id=1").fetchone()
    at, was, old_track, old_progress, old_duration, old_device, old_span = row or (None, 0, None, None, None, None, None)
    gap = now_ms - at if at is not None else 0
    if gap < 0:
        return  # the clock went back
    near = 0 < gap <= MISSED_MS
    same = bool(track and track == old_track and name == old_device and progress is not None and old_progress is not None)
    advance = progress - old_progress if same else None
    span = None  # the interval that goes on

    def end_at(ms):
        db.execute("UPDATE spans SET end_ms=MAX(end_ms,?) WHERE id=?", (int(min(ms, now_ms)), old_span))

    if was and old_span and gap > 0:
        left = old_duration - old_progress if old_duration and old_progress is not None else None
        if same and abs(advance - gap) <= JITTER_MS:  # progress moved like the clock, even across missed readings
            end_at(now_ms if playing else at + advance)
            span = old_span if playing else None
        elif near and same and not playing and 0 <= advance <= gap + JITTER_MS:  # paused: it played this much more
            end_at(at + advance)
        elif near and left is not None and left >= 0 and progress is not None and abs(left + progress - gap) <= JITTER_MS:
            if playing and same:  # the same track on repeat
                end_at(now_ms)
                span = old_span
            elif track != old_track:  # the track ran to its end and the next one began
                end_at(at + left)
    if playing and span is None:
        start = now_ms  # nothing proven before this reading
        if near and not was and same and 0 <= advance <= gap + JITTER_MS:  # resumed after a pause
            start = max(at, now_ms - advance)
        elif near and old_track and track != old_track and progress <= gap:
            start = max(at, now_ms - progress)  # another track began since the last reading
        if old_span:
            db.execute("DELETE FROM spans WHERE id=? AND end_ms<=start_ms", (old_span,))  # proved nothing
        span = db.execute("INSERT INTO spans(track_id,track,artists,duration_s,device,device_type,start_ms,end_ms) VALUES(?,?,?,?,?,?,?,?)",
                          (track, item.get("name"), ", ".join(a["name"] for a in item.get("artists", [])),
                           int(item.get("duration_ms", 0) / 1000), name, device.get("type"), int(start), now_ms)).lastrowid
    db.execute("INSERT OR REPLACE INTO observed VALUES(1,?,?,?,?,?,?,?)",
               (now_ms, int(playing), track, progress, item.get("duration_ms"), name, span))


def record_state(db, state, now_ms):
    """One observation of /me/player: the confirmed intervals, then the list of plays (extend one or start a new one)."""
    with db:
        follow(db, state, now_ms)
    if not state or not state.get("is_playing") or not (state.get("item") or {}).get("id"):
        return
    item, device = state["item"], state.get("device") or {}
    start = now_ms - int(state.get("progress_ms") or 0)
    last = db.execute("SELECT id,track_id,device,end_ms FROM plays WHERE origin='live' ORDER BY id DESC LIMIT 1").fetchone()
    with db:
        if last and last[1] == item["id"] and last[2] == device.get("name") and now_ms - last[3] <= GAP_MS:
            db.execute("UPDATE plays SET end_ms=? WHERE id=?", (now_ms, last[0]))
        else:
            previous_end = last[3] if last else 0
            db.execute("INSERT INTO plays(track_id,track,artists,album,duration_s,device,device_type,start_ms,end_ms,origin) VALUES(?,?,?,?,?,?,?,?,?,'live')",
                       (item["id"], item.get("name"), ", ".join(a["name"] for a in item.get("artists", [])),
                        (item.get("album") or {}).get("name"), int(item.get("duration_ms", 0) / 1000), device.get("name"),
                        device.get("type"), max(start, previous_end, now_ms - EVERY_S * 1000), now_ms))


def record_recent(db, reply):
    """Spotify's own history fills the gaps, but says nothing about the device."""
    import datetime as dt
    for entry in (reply or {}).get("items", []):
        track = entry["track"]
        if not track.get("id"):
            continue
        end = int(dt.datetime.fromisoformat(entry["played_at"].replace("Z", "+00:00")).timestamp() * 1000)
        start = end - track.get("duration_ms", 0)
        if db.execute("SELECT 1 FROM plays WHERE track_id=? AND start_ms<? AND end_ms>?", (track["id"], end + GAP_MS, start - GAP_MS)).fetchone():
            continue
        with db:
            db.execute("INSERT INTO plays(track_id,track,artists,album,duration_s,start_ms,end_ms,origin) VALUES(?,?,?,?,?,?,?,'history')",
                       (track["id"], track.get("name"), ", ".join(a["name"] for a in track.get("artists", [])),
                        (track.get("album") or {}).get("name"), int(track.get("duration_ms", 0) / 1000), start, end))


def retry_delay(code, retry_after, failures):
    """Seconds to wait after an HTTP error: what Spotify asks for on 429, otherwise a short growing pause."""
    if code == 429:
        try:
            return max(float(retry_after), 1) + 1
        except (TypeError, ValueError):
            return min(10 * 2 ** min(failures - 1, 5), 300)
    return min(5 * 2 ** min(failures - 1, 6), 300)  # errors do not speed up with the readings


def poll():
    db, client, recent, failures = database(), Client(), 0, 0
    while True:
        began, pause = time.monotonic(), None
        try:
            if not CONFIG.is_file() or "refresh_token" not in CONFIG.read_text():
                pause = 60  # waiting for the one-time sign in
            else:
                state, at = client.player()
                if at is not None:
                    record_state(db, state, at)
                if time.time() - recent > 3600:  # Spotify history: once an hour, also if it fails
                    recent = time.time()
                    record_recent(db, client.get("/me/player/recently-played?limit=50"))
                failures = 0
        except urllib.error.HTTPError as e:
            failures += 1
            if e.code == 401:
                client.until = 0
            pause = retry_delay(e.code, e.headers.get("Retry-After"), failures)
            print(f"Spotify {e.code}, pause {pause:.0f} s: {e.read()[:200]!r}", flush=True)
        except Exception as e:
            failures += 1
            pause = min(EVERY_S * 2 ** min(failures - 1, 6), 120)
            print(f"erreur {type(e).__name__}: {str(e)[:200]}", flush=True)
        time.sleep(pause if pause is not None else max(1, EVERY_S - (time.monotonic() - began)))


def words(text):
    text = unicodedata.normalize("NFKD", (text or "").lower()).encode("ascii", "ignore").decode()
    return re.findall(r"[a-z]+", text)


def match(transcript, lyrics):
    """Share of the transcript's three-word sequences that are found in the lyrics."""
    t, l = words(transcript), words(re.sub(r"\[[\d:.]+\]", " ", lyrics or ""))
    if len(t) < MIN_WORDS or len(l) < 3:
        return 0.0
    known = {tuple(l[i:i + 3]) for i in range(len(l) - 2)}
    grams = [tuple(t[i:i + 3]) for i in range(len(t) - 2)]
    return sum(g in known for g in grams) / len(grams)


def clearly_lyrics(transcript, lyrics):
    """Strict test before setting anything aside: varied matches, and no stretch of other words (it could be an
    appointment said over the music)."""
    t, l = words(transcript), words(re.sub(r"\[[\d:.]+\]", " ", lyrics or ""))
    known = {tuple(l[i:i + 3]) for i in range(len(l) - 2)}
    covered, found = [False] * len(t), set()
    for i in range(len(t) - 2):
        gram = tuple(t[i:i + 3])
        if gram in known:
            found.add(gram)
            covered[i:i + 3] = [True] * 3
    longest = run = 0
    for c in covered:
        run = 0 if c else run + 1
        longest = max(longest, run)
    return len(found) >= MIN_DISTINCT and longest <= MAX_OTHER_RUN


def fetch_lyrics(db, track_id, track, artists, duration_s):
    """Lyrics from lrclib.net (only the title, artist and length are sent)."""
    row = db.execute("SELECT text,at FROM lyrics WHERE track_id=?", (track_id,)).fetchone()
    if row and (row[0] or time.time() - row[1] < 7 * 86400):
        return row[0]
    try:
        found = request("https://lrclib.net/api/search?" + urllib.parse.urlencode(
            {"track_name": track, "artist_name": (artists or "").split(",")[0]})) or []
    except Exception:
        return None  # not remembered: try again next time
    found = [f for f in found if f.get("plainLyrics")]
    found.sort(key=lambda f: abs((f.get("duration") or 0) - (duration_s or 0)))
    text = found[0]["plainLyrics"] if found else None
    with db:
        db.execute("INSERT OR REPLACE INTO lyrics VALUES(?,?,?)", (track_id, text, time.time()))
    return text


def judge(transcript, plays, lyrics_of, has_tasks=False):
    """(verdict, score, play): 'musique' is set aside, 'musique possible' is kept and only labelled."""
    best = ("parole", 0.0, None)
    for play in plays:
        if "airpods" in (play["device"] or "").lower():
            continue
        text = lyrics_of(play)
        score = match(transcript, text)
        if score >= POSSIBLE:
            # unknown device (Spotify's history says none) or noted to-dos: label only, never set aside
            sure = score >= MUSIC and play["device"] and not has_tasks and clearly_lyrics(transcript, text)
            verdict = "musique" if sure else "musique possible"
            if best[2] is None or (verdict == "musique", score) > (best[0] == "musique", best[1]):
                best = (verdict, score, play)
    return best


def has_tasks(journal_db, cid):
    try:
        row = journal_db.execute("SELECT tasks FROM summaries WHERE conversation_id=?", (cid,)).fetchone()
    except sqlite3.OperationalError:
        return False
    return bool(row and row[0] not in (None, "", "[]"))


def classify(db, journal_db, day):
    lo, hi = journal.day_bounds(day)
    db.row_factory = sqlite3.Row
    counts = {"musique": 0, "musique possible": 0}
    for cid, start, end in journal_db.execute("SELECT id,start_ms,end_ms FROM conversations WHERE start_ms>=? AND start_ms<?", (lo, hi)).fetchall():
        plays = db.execute("SELECT * FROM plays WHERE start_ms<=? AND end_ms>=?", (end + SLACK_MS, start - SLACK_MS)).fetchall()
        text = " ".join(r[0] for r in journal_db.execute("SELECT text FROM utterances WHERE conversation_id=? ORDER BY start_ms", (cid,)))
        verdict, score, play = judge(text, plays, lambda p: fetch_lyrics(db, p["track_id"], p["track"], p["artists"], p["duration_s"]),
                                     has_tasks(journal_db, cid)) if plays else ("parole", 0, None)
        with db:
            db.execute("DELETE FROM verdicts WHERE conversation_id=?", (cid,))
            if play is not None:
                counts[verdict] += 1
                db.execute("INSERT INTO verdicts VALUES(?,?,?,?,?,?,?)",
                           (cid, verdict, round(score, 2), play["track"], play["artists"], play["device"], time.time()))
    return counts


def songs(conversation_ids):
    """Ids of the conversations that are a song. Empty if Spotify is not set up."""
    if not DB.is_file() or not conversation_ids:
        return set()
    try:
        db = sqlite3.connect(f"file:{DB}?mode=ro", uri=True, timeout=10)
        return {r[0] for r in db.execute("SELECT conversation_id FROM verdicts WHERE verdict='musique'")} & set(conversation_ids)
    except sqlite3.Error:
        return set()


if __name__ == "__main__":
    os.umask(0o077)
    command = sys.argv[1] if len(sys.argv) > 1 else "poll"
    if command == "auth":
        host = sys.argv[2] if len(sys.argv) > 2 else os.environ.get("MNEMO_SSH", "")
        if not host or host.startswith("-"):
            sys.exit("usage: spotify.py auth <ssh-host>   (or set MNEMO_SSH)")
        auth(host)
    elif command == "classify":
        import datetime as dt
        day = sys.argv[2] if len(sys.argv) > 2 else (dt.datetime.now(journal.PARIS).date() - dt.timedelta(days=1)).isoformat()
        print(day, classify(database(), journal.connect(readonly=True), day))
    else:
        poll()
