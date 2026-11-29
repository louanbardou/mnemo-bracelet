import os, sqlite3, tempfile, unittest
from pathlib import Path
os.environ["DATA"] = tempfile.mkdtemp()
import spotify

SONG = "[00:12.00] Je compte les galets le long de la riviere ce soir\n[00:18.00] et les lumieres de la ville dansent sur l'eau"
SUNG = "je compte les galets le long de la rivière ce soir et les lumières de la ville dansent"
TALK = "on se retrouve demain matin devant la gare pour le dossier de la bibliothèque"


def play(device="Enceinte Salon"):
    return {"device": device}


class Songs(unittest.TestCase):
    def judge(self, text, plays):
        return spotify.judge(text, plays, lambda p: SONG)[0]

    def test_lyrics_on_a_speaker_or_phone_are_music(self):
        self.assertEqual(self.judge(SUNG, [play()]), "musique")
        self.assertEqual(self.judge(SUNG, [play("iPhone")]), "musique")

    def test_real_speech_over_music_is_kept(self):
        self.assertEqual(self.judge(TALK, [play()]), "parole")
        self.assertNotEqual(self.judge(SUNG + " " + TALK + " " + TALK, [play()]), "musique")  # never set aside

    def test_airpods_short_text_and_missing_lyrics_never_discard(self):
        self.assertEqual(self.judge(SUNG, [play("AirPods de Test")]), "parole")
        self.assertEqual(self.judge("je compte les galets", [play()]), "parole")
        self.assertEqual(spotify.judge(SUNG, [play()], lambda p: None)[0], "parole")

    def test_appointment_over_a_song_is_never_set_aside(self):
        said = SUNG + " " + SUNG + " rappelle le médecin jeudi à quinze heures"
        self.assertNotEqual(self.judge(said, [play()]), "musique")
        self.assertNotEqual(spotify.judge(SUNG, [play()], lambda p: SONG, has_tasks=True)[0], "musique")

    def test_unknown_device_and_repeated_common_phrase_never_discard(self):
        self.assertNotEqual(self.judge(SUNG, [play(None)]), "musique")
        phrase = "je ne sais pas " * 4
        self.assertNotEqual(spotify.judge(phrase, [play()], lambda p: phrase)[0], "musique")

    def test_observations_merge_into_one_play(self):
        db = spotify.database(Path(tempfile.mkdtemp()) / "s.db")
        state = {"is_playing": True, "progress_ms": 5000, "item": {"id": "t", "name": "n", "artists": [{"name": "a"}], "duration_ms": 180000},
                 "device": {"name": "Enceinte", "type": "Speaker"}}
        for n in range(4):
            spotify.record_state(db, state, 1_000_000_000 + n * 60_000)
        spotify.record_state(db, {**state, "is_playing": False}, 1_000_200_000)
        self.assertEqual(db.execute("SELECT COUNT(*), MAX(end_ms-start_ms) FROM plays").fetchone(), (1, 180_000 + spotify.EVERY_S * 1000))


T = 1_800_000_000_000


def reading(progress_s, playing=True, track="t", device="Smartphone", duration_s=180):
    return {"is_playing": playing, "progress_ms": int(progress_s * 1000), "device": {"name": device, "type": "Smartphone"},
            "item": {"id": track, "name": track, "artists": [{"name": "a"}], "duration_ms": duration_s * 1000}}


class Confirmed(unittest.TestCase):
    """spans: only what the readings and progress_ms prove."""

    def setUp(self):
        self.db = spotify.database(Path(tempfile.mkdtemp()) / "s.db")

    def see(self, at_s, state):
        spotify.record_state(self.db, state, T + int(at_s * 1000))

    def spans(self):
        return [(t, (a - T) / 1000, (b - T) / 1000) for t, a, b in
                self.db.execute("SELECT track_id,start_ms,end_ms FROM spans WHERE end_ms>start_ms ORDER BY start_ms")]

    def test_ten_second_pause_is_an_exact_hole(self):
        for at, p, on in [(0, 30, True), (5, 35, True), (10, 40, True), (15, 42, False), (20, 42, False), (25, 45, True), (30, 50, True)]:
            self.see(at, reading(p, on))  # paused from 12 s to 22 s
        self.assertEqual(self.spans(), [("t", 0, 12), ("t", 22, 30)])

    def test_pause_falling_between_missed_polls_claims_nothing_there(self):
        self.see(0, reading(30)); self.see(5, reading(35))
        self.see(60, reading(80))  # 55 s later, only 45 s of progress: somewhere 10 s are missing
        self.see(65, reading(85))
        self.assertEqual(self.spans(), [("t", 0, 5), ("t", 60, 65)])

    def test_missed_polls_with_matching_progress_are_proven(self):
        self.see(0, reading(30)); self.see(90, reading(120.5))
        self.assertEqual(self.spans(), [("t", 0, 90)])

    def test_short_pause_between_two_polls_is_not_claimed(self):
        self.see(0, reading(30)); self.see(5, reading(31)); self.see(10, reading(36))
        self.assertEqual(self.spans(), [("t", 5, 10)])

    def test_pause_or_resume_seen_after_a_long_gap(self):
        self.see(0, reading(30)); self.see(5, reading(35))
        self.see(100, reading(50, False))  # it may have stopped and started again: nothing more is sure
        self.see(200, reading(55))
        self.see(205, reading(60))
        self.assertEqual(self.spans(), [("t", 0, 5), ("t", 200, 205)])

    def test_resume_never_starts_before_the_last_paused_reading(self):
        self.see(0, reading(42, False)); self.see(5, reading(48.5))
        self.assertEqual(self.spans(), [("t", 0, 5)])

    def test_seek_forward_and_backward_leave_a_hole(self):
        self.see(0, reading(30)); self.see(5, reading(35)); self.see(10, reading(100)); self.see(15, reading(105))
        self.see(20, reading(3)); self.see(25, reading(8))
        self.assertEqual(self.spans(), [("t", 0, 5), ("t", 10, 15), ("t", 20, 25)])

    def test_seek_while_paused(self):
        self.see(0, reading(30)); self.see(5, reading(35)); self.see(10, reading(120, False)); self.see(15, reading(30, False))
        self.see(20, reading(100)); self.see(25, reading(105))
        self.assertEqual(self.spans(), [("t", 0, 5), ("t", 20, 25)])

    def test_skip_to_another_track(self):
        self.see(0, reading(30)); self.see(5, reading(35)); self.see(10, reading(2, track="u")); self.see(15, reading(7, track="u"))
        self.assertEqual(self.spans(), [("t", 0, 5), ("u", 8, 15)])

    def test_track_ends_and_the_next_one_follows(self):
        self.see(0, reading(172)); self.see(5, reading(177)); self.see(10, reading(2, track="u"))
        self.assertEqual(self.spans(), [("t", 0, 8), ("u", 8, 10)])

    def test_same_track_on_repeat_is_continuous(self):
        self.see(0, reading(172)); self.see(5, reading(177)); self.see(10, reading(2)); self.see(15, reading(7))
        self.assertEqual(self.spans(), [("t", 0, 15)])

    def test_nothing_playing_then_resumed_mid_track(self):
        self.see(0, reading(30)); self.see(5, reading(35)); self.see(10, None); self.see(15, reading(90)); self.see(20, reading(95))
        self.assertEqual(self.spans(), [("t", 0, 5), ("t", 15, 20)])

    def test_frozen_progress_proves_nothing_and_leaves_no_rows(self):
        for n in range(20):
            self.see(n * 5, reading(30))
        self.assertEqual(self.spans(), [])
        self.assertLessEqual(self.db.execute("SELECT COUNT(*) FROM spans").fetchone()[0], 1)

    def test_change_of_device_starts_again(self):
        self.see(0, reading(30)); self.see(5, reading(35)); self.see(10, reading(40, device="AirPods de Test"))
        self.see(15, reading(45, device="AirPods de Test"))
        self.assertEqual(self.db.execute("SELECT device,start_ms-?,end_ms-? FROM spans ORDER BY id", (T, T)).fetchall(),
                         [("Smartphone", 0, 5000), ("AirPods de Test", 10000, 15000)])

    def test_restart_of_the_poller_and_clock_going_back(self):
        path = Path(tempfile.mkdtemp()) / "s.db"
        self.db = spotify.database(path)
        self.see(0, reading(30))
        self.db.close()
        self.db = spotify.database(path)
        self.see(5, reading(35))
        self.see(2, reading(99))  # ignored
        self.assertEqual(self.spans(), [("t", 0, 5)])

    def test_existing_database_is_upgraded_without_loss(self):
        path = Path(tempfile.mkdtemp()) / "old.db"
        old = sqlite3.connect(path)
        old.executescript("""PRAGMA journal_mode=WAL;
          CREATE TABLE plays(id INTEGER PRIMARY KEY, track_id TEXT NOT NULL, track TEXT, artists TEXT, album TEXT,
            duration_s INTEGER, device TEXT, device_type TEXT, start_ms INTEGER NOT NULL, end_ms INTEGER NOT NULL, origin TEXT NOT NULL);
          CREATE TABLE lyrics(track_id TEXT PRIMARY KEY, text TEXT, at REAL);
          INSERT INTO plays(track_id,start_ms,end_ms,origin) VALUES('old',1,2,'live');
          INSERT INTO lyrics VALUES('old','x',0);""")
        old.close()
        for _ in range(2):
            self.db = spotify.database(path)
        self.assertEqual(self.db.execute("SELECT COUNT(*) FROM plays").fetchone()[0], 1)
        self.assertEqual(self.db.execute("SELECT COUNT(*) FROM lyrics").fetchone()[0], 1)
        self.assertEqual(self.spans(), [])

    def test_rate_limit_follows_retry_after(self):
        self.assertEqual(spotify.retry_delay(429, "7", 1), 8)
        self.assertEqual(spotify.retry_delay(429, None, 1), 10)
        self.assertEqual(spotify.retry_delay(503, None, 1), 5)
        self.assertEqual(spotify.retry_delay(503, None, 30), 300)


if __name__ == "__main__":
    unittest.main()
