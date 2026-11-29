import json, os, tempfile, unittest
from pathlib import Path
from unittest import mock
os.environ["DATA"] = tempfile.mkdtemp()
import journal, spotify, songfilter, transcribe

journal.DATA = Path(os.environ["DATA"])
SONG = "[00:01.00] je compte les galets le long de la riviere ce soir\net les lumieres de la ville dansent sur l eau\nje ne sais pas"
A, B = "je compte les galets le long de la rivière ce soir", "et les lumières de la ville dansent sur l'eau"
MEETING = "rappelle le médecin jeudi à quinze heures"
TALK = "tu peux m'envoyer le dossier du boulot"
NOISE = "oh baby oh baby"
T = 1_800_000_000_000


def down(*a):
    raise PermissionError("groq_key")


def knows_dossier(texts, play, lyrics):
    return {n for n, t in enumerate(texts, 1) if "dossier" in t}


class Filter(unittest.TestCase):
    def setUp(self):
        journal.DATA = Path(tempfile.mkdtemp())
        spotify.DB = journal.DATA / "spotify.db"
        self.db = songfilter.database()
        self.gate, self.asked = songfilter.Gate(), []

    def line(self, start_s, text, length_s=4):
        return {"start_ms": T + int(start_s * 1000), "end_ms": T + int((start_s + length_s) * 1000), "text": text, "lang": "fr"}

    def say(self, *texts):
        """One 4 s sentence every 5 s from T."""
        return journal.add_conversation(self.db, [self.line(n * 5, t) for n, t in enumerate(texts)])

    def music(self, until_s=60, device="Smartphone", paused=None, polls=None, track="t"):
        """Reads a simulated player every 5 s, optionally paused during [a, b)."""
        s = spotify.database(spotify.DB)
        for at in polls if polls is not None else range(0, until_s + 1, 5):
            progress, on = at, True
            if paused and at >= paused[0]:
                progress = paused[0] if at < paused[1] else at - (paused[1] - paused[0])
                on = at >= paused[1]
            spotify.record_state(s, {"is_playing": on, "progress_ms": progress * 1000, "device": {"name": device},
                                     "item": {"id": track, "name": "n", "artists": [], "duration_ms": 600_000}}, T + at * 1000)
        s.close()

    def run_filter(self, later=200, model=knows_dossier):
        def recorded(texts, play, lyrics):
            self.asked.append(list(texts))
            return model(texts, play, lyrics)
        return songfilter.run_once(self.db, T + int(later * 1000), lambda p: SONG, recorded, self.gate)

    def texts(self):
        return [r[0] for r in self.db.execute("SELECT text FROM utterances ORDER BY start_ms")]

    def checked(self):
        return self.db.execute("SELECT COUNT(*) FROM song_checked").fetchone()[0]

    def binned(self):
        return self.db.execute("SELECT COUNT(*) FROM song_lines").fetchone()[0]

    def test_music_for_the_app_says_when_and_on_what_but_no_title(self):
        self.music(30, device="iPhone")
        found = songfilter.music(T, T + 60_000)
        self.assertEqual(found["seen_ms"], T + 30_000)
        self.assertEqual([set(p) for p in found["spans"]], [{"start_ms", "end_ms", "device_type"}])
        self.assertEqual(songfilter.music(T + 40_000, T + 60_000)["spans"], [])
        for lo, hi in ((T, T), (T, T + 3 * 3600_000), (-1, 5)):
            with self.assertRaises(ValueError):
                songfilter.music(lo, hi)

    def test_music_for_the_app_joins_a_track_change_but_not_a_pause(self):
        s = spotify.database(spotify.DB)
        rows = [("a", 0, 30), ("b", 34, 60), ("b", 70, 90), ("c", 100, 120)]
        with s:
            for track, a, b in rows:
                s.execute("INSERT INTO spans(track_id,device,device_type,start_ms,end_ms) VALUES(?,?,?,?,?)",
                          (track, "iPhone", "Smartphone", T + a * 1000, T + b * 1000))
            s.execute("INSERT INTO observed(id,at_ms,playing) VALUES(1,?,1)", (T + 120_000,))
        s.close()
        found = songfilter.music(T, T + 200_000)["spans"]
        self.assertEqual([((p["start_ms"] - T) // 1000, (p["end_ms"] - T) // 1000) for p in found], [(0, 60), (70, 90), (100, 120)])

    def test_music_for_the_app_leaves_airpods_out(self):
        self.music(30, device="AirPods Pro")
        self.assertEqual(songfilter.music(T, T + 60_000)["spans"], [])

    def test_while_music_plays_the_default_is_to_remove(self):
        cid = self.say(A, TALK, "mal transcrit rien à voir", "rendez-vous jeudi à 15h", B)
        with self.db:
            self.db.execute("INSERT INTO summaries VALUES(?,'t','s','[]',5,0)", (cid,))
        self.music()
        self.assertEqual(self.run_filter(), 3)
        self.assertEqual(self.texts(), [TALK, "rendez-vous jeudi à 15h"])
        self.assertEqual(self.asked, [[TALK, "mal transcrit rien à voir"]])
        self.assertIsNone(self.db.execute("SELECT 1 FROM summaries").fetchone())
        self.assertEqual(self.db.execute("SELECT COUNT(*) FROM utterances_fts WHERE utterances_fts MATCH 'riviere'").fetchone()[0], 0)

    def test_sentence_said_during_a_ten_second_pause_is_kept(self):
        # paused from 20 s to 30 s: even words close to nothing, or to the lyrics, stay
        journal.add_conversation(self.db, [self.line(5, NOISE), self.line(21, "attends deux secondes je lui parle", 3),
                                           self.line(25, A, 4), self.line(40, NOISE + " yeah")])
        self.music(paused=(20, 30))
        self.assertEqual(self.run_filter(model=lambda *a: set()), 2)
        self.assertEqual(self.texts(), ["attends deux secondes je lui parle", A])

    def test_sixty_percent_rule(self):
        journal.add_conversation(self.db, [self.line(17.5, NOISE, 5),         # 50 % inside: kept
                                           self.line(28, NOISE + " ah", 7)])  # 71 % inside: removed
        self.music(paused=(20, 30))
        self.assertEqual(self.run_filter(model=lambda *a: set()), 1)
        self.assertEqual(self.texts(), [NOISE])

    def test_sentence_across_missed_polls_is_kept(self):
        journal.add_conversation(self.db, [self.line(20, A)])
        s = spotify.database(spotify.DB)
        for at, progress in [(0, 0), (5, 5), (60, 50), (65, 55)]:
            spotify.record_state(s, {"is_playing": True, "progress_ms": progress * 1000, "device": {"name": "Smartphone"},
                                     "item": {"id": "t", "duration_ms": 600_000}}, T + at * 1000)
        s.close()
        self.assertEqual(self.run_filter(), 0)
        self.assertEqual((self.texts(), self.checked(), self.asked), ([A], 1, []))

    def test_no_music_or_airpods_keeps_everything(self):
        self.say(A, B, NOISE)
        self.music(device="AirPods de Test")
        self.assertEqual(self.run_filter(), 0)
        self.assertEqual((len(self.texts()), self.checked(), self.asked), (3, 3, []))

    def test_old_plays_and_history_never_remove(self):
        self.say(A, NOISE)
        s = spotify.database(spotify.DB)
        with s:
            for device, origin in [("Smartphone", "live"), (None, "history")]:
                s.execute("INSERT INTO plays(track_id,device,start_ms,end_ms,origin) VALUES('t',?,?,?,?)",
                          (device, T - 1000, T + 60_000, origin))
        s.close()
        self.music(polls=[60])  # the new poller has only just started
        self.assertEqual(self.run_filter(), 0)
        self.assertEqual(len(self.texts()), 2)

    def test_model_unavailable_never_removes_even_after_the_hold(self):
        cid = self.say(NOISE, TALK)
        self.music()
        self.assertEqual(self.run_filter(100, down), 0)
        self.assertEqual(songfilter.held_back(self.db, T + 100_000), {cid})
        for later in (700, 5000, 90_000):
            self.assertEqual(self.run_filter(later, down), 0)
        self.assertEqual((len(self.texts()), self.checked(), self.binned()), (2, 0, 0))
        self.assertEqual(songfilter.held_back(self.db, T + 700_000), set())  # shown after 10 minutes
        self.assertEqual(self.run_filter(100_000), 1)  # evaluated again once the model answers
        self.assertEqual(self.texts(), [TALK])

    def test_lyrics_match_removes_even_without_the_model(self):
        self.say(A, NOISE)
        self.music()
        self.assertEqual(self.run_filter(model=down), 1)
        self.assertEqual((self.texts(), self.checked()), ([NOISE], 0))

    def test_malformed_replies_are_not_decisions(self):
        self.say(NOISE, TALK)
        self.music()
        bad = ["", "{}", "[]", "null", "not json", '{"": []}', '{"conversation": null}', '{"conversation": "1"}',
               '{"conversation": {}}', '{"conversation": ["1"]}', '{"conversation": [0]}', '{"conversation": [3]}',
               '{"conversation": [true]}', '{"conversation": [1.0]}', '{"conversations": [1]}', '{"conversation": [], "x": 1}']
        replies = [{"choices": [{"message": {"content": c}, "finish_reason": "stop"}]} for c in bad]
        replies += [{}, {"choices": []}, {"choices": [{"message": {"content": None}}]},
                    {"choices": [{"message": {"content": '{"conversation": []}'}, "finish_reason": "length"}]}]
        for n, reply in enumerate(replies):
            with mock.patch.object(transcribe, "http", return_value=reply):
                self.gate = songfilter.Gate()
                self.assertEqual(self.run_filter(1000 + n * 100, songfilter.ask_model), 0, reply)
            self.assertEqual((self.binned(), self.checked(), self.gate.failures), (0, 0, 1), reply)
        good = {"choices": [{"message": {"content": json.dumps({"conversation": [2]})}, "finish_reason": "stop"}]}
        with mock.patch.object(transcribe, "http", return_value=good):
            self.gate = songfilter.Gate()
            self.assertEqual(self.run_filter(90_000, songfilter.ask_model), 1)
        self.assertEqual(self.texts(), [TALK])

    def test_unreadable_groq_key_and_unreadable_spotify_database(self):
        self.say(NOISE)
        self.music()
        self.assertEqual(self.run_filter(model=songfilter.ask_model), 0)  # no groq_key file in this folder
        self.assertEqual((self.binned(), self.checked()), (0, 0))
        spotify.DB.write_bytes(b"not a database" * 100)
        for suffix in ("-wal", "-shm"):
            Path(str(spotify.DB) + suffix).unlink(missing_ok=True)
        with self.assertRaises(Exception):
            self.run_filter(1000)
        self.assertEqual((self.texts(), self.checked()), ([NOISE], 0))

    def test_waits_for_spotify_readings_then_gives_up_by_keeping(self):
        self.say(NOISE)
        self.assertEqual(self.run_filter(), 0)  # no database at all
        self.music(until_s=0)
        self.assertEqual(self.run_filter(), 0)  # last reading is before the end of the sentence
        self.assertEqual(self.checked(), 0)
        self.run_filter(90_000)
        self.assertEqual((self.checked(), self.binned()), (1, 0))

    def test_kept_sentences_are_not_blocked_by_a_failing_model(self):
        journal.add_conversation(self.db, [self.line(5, NOISE)])
        other = journal.add_conversation(self.db, [self.line(100, "bonjour tout le monde")])
        self.music()
        s = spotify.database(spotify.DB)
        for at in (65, 110):
            spotify.record_state(s, None, T + at * 1000)  # the music stopped
        s.close()
        self.run_filter(150, down)
        self.assertNotIn(other, songfilter.held_back(self.db, T + 150_000))

    def test_requests_are_batched_spaced_and_backed_off(self):
        journal.add_conversation(self.db, [self.line(n, f"phrase numero {n} " + "x" * 300, 1) for n in range(45)])
        self.music()
        for later in (200, 205, 215):
            self.run_filter(later, down)
        self.assertEqual(len(self.asked), 1)  # pause after a failure

        def limited(*a):
            raise transcribe.Wait(300, "429")
        self.run_filter(400, limited)
        self.run_filter(650, down)
        self.assertEqual(len(self.asked), 2)
        for n in range(40):
            self.run_filter(800 + n * 10)
        sizes = [len(a) for a in self.asked[2:]]
        self.assertEqual(sizes, [20, 20, 5])
        used = [r for r in self.db.execute("SELECT at,tokens FROM song_usage")]
        for at, _ in used:
            self.assertLessEqual(sum(t for a, t in used if at - 60 < a <= at), songfilter.MINUTE_TOKENS)
        self.assertEqual(self.texts(), [])

    def test_a_few_young_sentences_wait_to_share_a_request(self):
        self.say(NOISE)
        self.music()
        self.run_filter(60)
        self.assertEqual(self.asked, [])

    def test_restored_lines_are_never_removed_again(self):
        self.say(A, B)
        self.music()
        self.run_filter()
        self.assertEqual(self.db.execute("SELECT COUNT(*) FROM conversations").fetchone()[0], 0)
        first = self.db.execute("SELECT id FROM song_lines ORDER BY start_ms").fetchone()[0]
        self.assertTrue(songfilter.restore(self.db, first))
        self.assertEqual(self.run_filter(300), 0)
        self.assertEqual(self.texts(), [A])

    def test_restored_during_a_request_is_left_alone(self):
        self.say(NOISE)
        self.music()

        def meanwhile(texts, play, lyrics):
            with self.db:
                self.db.execute("INSERT INTO song_checked SELECT id,start_ms FROM utterances")
            return set()
        self.assertEqual(self.run_filter(model=meanwhile), 0)
        self.assertEqual(self.texts(), [NOISE])

    def test_appointments_and_deadlines(self):
        for text in (MEETING, "on a rendez-vous", "Réunion déplacée", "on se voit à 15h30", "à 9 heures", "la date limite approche"):
            self.assertTrue(songfilter.GUARD.search(songfilter.plain(text)), text)
        self.assertFalse(songfilter.GUARD.search(songfilter.plain(NOISE)))

    def test_held_until_checked_but_never_for_ever(self):
        cid = self.say(MEETING)
        self.assertEqual(songfilter.held_back(self.db, T + 30_000), {cid})
        self.music()
        self.run_filter()
        self.assertEqual(songfilter.held_back(self.db, T + 200_000), set())
        self.say("autre phrase")
        self.assertEqual(songfilter.held_back(self.db, T + songfilter.GIVE_UP_MS + 60_000), set())

    def test_the_old_thread_entry_point_does_nothing(self):
        self.assertIsNone(songfilter.start())


if __name__ == "__main__":
    unittest.main()
