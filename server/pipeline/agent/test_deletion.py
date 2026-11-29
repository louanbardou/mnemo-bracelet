#!/usr/bin/env python3
"""Deletion, end to end on invented data in a temporary folder, through both HTTP services. No network, no model."""
import datetime as dt, io, json, os, socket, subprocess, sys, tempfile, threading, time, unittest, urllib.error, urllib.request, uuid
from contextlib import redirect_stderr, redirect_stdout
from http.server import ThreadingHTTPServer
from pathlib import Path
from unittest import mock
TMP = tempfile.mkdtemp()
os.environ.update(DATA=TMP, LIFE_DIR=TMP, LIFE_DB=os.path.join(TMP, "absent", "life.db"))  # never a real journal
import numpy as np
import ask_server, chapters, deletion, ia, journal, reconcile, songfilter, tasks, transcribe, views

journal.embed = lambda texts, kind: np.ones((len(texts), 4), "float32") / 2
DAY, TODAY = "2026-11-27", dt.date(2026, 11, 29)
READ, UPLOAD, IA = "r" * 43, "u" * 43, "i" * 24
HERE = Path(__file__).resolve().parent
SERVER = next(p for p in (HERE.parents[1] / "server.py", HERE / "server.py") if p.is_file())


def at(hour, minute=0, second=0, day=27):
    return int(dt.datetime(2026, 11, day, hour, minute, second, tzinfo=journal.PARIS).timestamp() * 1000)


def free_port():
    with socket.socket() as s:
        s.bind(("127.0.0.1", 0))
        return s.getsockname()[1]


def asker(part, texts):
    """One subject per conversation, quoting its first word; the title quotes them all, as a real model could."""
    subjects = [{"text": f"sujet {t.split()[0]}", "ids": [c["id"]]} for c, t in part if c["keep"]]
    data = {"title": " ".join(t.split()[0] for _, t in part), "tasks_fr": ["fr " + t for t in texts]}
    return data, subjects


def build(db, day=DAY):
    conversations = chapters.load(db, day)
    evidence = chapters.evidence_for(day)
    blocks = chapters.build(conversations, asker, lambda *_: None, evidence, lambda text: {"links": []}, lambda *_: None)
    chapters.save(db, day, conversations, blocks, evidence)
    return blocks


class Base(unittest.TestCase):
    def setUp(self):
        for p in sorted(Path(TMP).rglob("*"), reverse=True):
            if p.name not in ("token", "read_token", "ia_password", "ia.json"):
                p.rmdir() if p.is_dir() else p.unlink()
        for name, value in (("token", UPLOAD), ("read_token", READ), ("ia_password", IA), ("ia.json", '{"enabled": true}')):
            (Path(TMP) / name).write_text(value)
        self.db = deletion.database()
        self.db.executescript(songfilter.SCHEMA)
        self.addCleanup(self.db.close)

    def talk(self, word, start, long=True, todo=(), region=True):
        """A transcribed conversation with its audio region marked as sent, embedded, summarised."""
        text = f"{word} " + ("blabla " * 60 if long else "")
        path = f"20261127/{word}.bseg"
        cid = journal.add_conversation(self.db, [{"start_ms": start, "end_ms": start + 20_000, "text": text, "lang": "fr",
                                                  "audio_path": path}])
        with self.db:
            if region:
                self.speech(path, start, start + 20_000)
                self.db.execute("INSERT INTO sent VALUES(?, 0, 1)", (path,))
            self.db.execute("INSERT INTO summaries VALUES(?,?,?,?,1,1)",
                            (cid, f"titre {word}", f"resume {word}", json.dumps([f"tache {t}" for t in todo])))
        journal.index_missing(self.db)
        transcribe.write_day(self.db, journal.when(start)[:10])
        return cid

    def speech(self, path, start, end, a=0):
        self.db.execute("INSERT OR IGNORE INTO segments VALUES(?,?,20,20,'vad_done','v',NULL,?)", (path, start, time.time()))
        self.db.execute("INSERT INTO speech VALUES(?,?,?,?,?,1)", (path, a, a + (end - start) / 1000, start, end))

    def files(self):
        return {p.name: p.read_text() for p in (Path(TMP) / "journal").rglob("*.md")}

    def row(self, day=DAY):
        return self.db.execute("SELECT signature, blocks FROM day_overview WHERE day=?", (day,)).fetchone()

    def blocks(self):
        return json.loads(self.row()[1])

    def delete(self, *ids):
        return deletion.delete(("conversations", list(ids)))

    def assert_gone(self, words, ids):
        """Nowhere a reader looks."""
        seen = [json.dumps(views.day(self.db, DAY), ensure_ascii=False), json.dumps(journal.list_day(self.db, DAY)),
                *self.files().values()]
        for w in words:
            seen.append(json.dumps(journal.search(self.db, w, semantic=False)))
            seen.append(json.dumps(journal.search(self.db, w)))  # embeddings too
            for target in (f"/search?q={w}", f"/day?date={DAY}", "/days"):
                seen.append(ia.respond(target, "Bearer " + IA, "t")[2].decode())
        for cid in ids:
            self.assertIsNone(views.conversation(self.db, cid))
            self.assertEqual(journal.get_conversation(self.db, cid)["lines"], [])
            self.assertEqual(ia.respond(f"/conversation?id={cid}", "Bearer " + IA, "t")[0], 404)
        for w in words:
            for text in seen:
                self.assertNotIn(w, text)
            self.assertEqual(self.db.execute("SELECT COUNT(*) FROM utterances_fts WHERE utterances_fts MATCH ?", (w,)).fetchone()[0], 0)
            self.assertNotIn(w, str(self.db.execute("SELECT * FROM day_overview").fetchall()))
            self.assertNotIn(w, str(self.db.execute("SELECT * FROM summaries").fetchall()))


class Http(Base):
    @classmethod
    def setUpClass(cls):
        cls.ask = ThreadingHTTPServer(("127.0.0.1", 0), ask_server.Handler)
        threading.Thread(target=cls.ask.serve_forever, daemon=True).start()
        (Path(TMP) / "token").write_text(UPLOAD)
        cls.port = free_port()
        cls.public = subprocess.Popen([sys.executable, str(SERVER)], env={**os.environ, "DATA": TMP, "PORT": str(cls.port),
                                      "ASK_URL": f"http://127.0.0.1:{cls.ask.server_port}/ask"}, stderr=subprocess.DEVNULL)
        for _ in range(100):
            try:
                socket.create_connection(("127.0.0.1", cls.port), 1).close()
                break
            except OSError:
                time.sleep(0.05)

    @classmethod
    def tearDownClass(cls):
        cls.public.terminate()
        cls.public.wait()
        cls.ask.shutdown()

    def call(self, path, body=None, key=READ, port=None):
        data = body if isinstance(body, (bytes, type(None))) else json.dumps(body).encode()
        request = urllib.request.Request(f"http://127.0.0.1:{port or self.port}{path}", data, {"Authorization": "Bearer " + key})
        try:
            with urllib.request.urlopen(request, timeout=20) as r:
                return r.status, json.loads(r.read())
        except urllib.error.HTTPError as e:
            return e.code, json.loads(e.read())

    def post(self, body, **kw):
        out = io.StringIO()
        with redirect_stdout(out):
            result = self.call("/bracelet/api/delete", body, **kw)
        self.log = out.getvalue()
        return result

    def test_block_through_both_services(self):
        a = self.talk("zebulon", at(9), todo=["zebulontache"])
        frag = self.talk("quasar", at(9, 5), long=False)
        keep = self.talk("tournesol", at(20), todo=["arroser"])
        with mock.patch.object(chapters, "PERIODS", (("Matin", 0, 12, 1), ("Soir", 12, 24, 1))):
            build(self.db)
        morning, evening = self.blocks()
        self.assertEqual((morning["conversation_ids"], morning["fragment_ids"]), ([a], [frag]))
        _, day = self.call(f"/bracelet/api/day?date={DAY}")
        start = day["overview"][0]["start_ms"]
        self.assertIs(type(start), int)
        self.assertEqual(self.post({"date": DAY, "block_start_ms": start}), (200, {"deleted": 2}))
        self.assertEqual(self.log, "delete: 2 conversation(s)\n")
        self.assertEqual(self.blocks(), [evening])  # the other block is untouched
        self.assert_gone(["zebulon", "quasar"], [a, frag])
        self.assertIn("tournesol", "".join(self.files().values()))
        self.assertEqual(self.call(f"/bracelet/api/conversation?id={a}")[0], 404)
        self.assertEqual(self.call(f"/bracelet/api/conversation?id={keep}")[0], 200)
        self.assertEqual([c["id"] for c in self.call(f"/bracelet/api/day?date={DAY}")[1]["conversations"]], [keep])
        self.assertEqual(list(chapters.stale(self.db, TODAY)), [])  # nothing to redo at night
        self.assertEqual(self.post({"date": DAY, "block_start_ms": start}), (200, {"deleted": 0}))
        self.assertEqual(self.blocks(), [evening])

    def test_conversations_and_refusals(self):
        a, b = self.talk("zebulon", at(9)), self.talk("tournesol", at(15))
        for body in ({}, [], "x", {"conversation_ids": []}, {"conversation_ids": [True]}, {"conversation_ids": ["1"]},
                     {"conversation_ids": [1.0]}, {"conversation_ids": [-1]}, {"conversation_ids": [2 ** 63]},
                     {"conversation_ids": list(range(1, 502))}, {"conversation_ids": [a], "date": DAY},
                     {"date": DAY}, {"date": "2026-13-01", "block_start_ms": 1}, {"date": "20261127", "block_start_ms": 1},
                     {"date": DAY, "block_start_ms": "1"}, {"date": DAY, "block_start_ms": 1.5},
                     {"date": "../../etc", "block_start_ms": 1}, b"not json", b"[" * 4000):
            self.assertEqual(self.post(body)[0], 400, str(body)[:60])
        self.assertEqual(self.post(b"x" * 9000)[0], 413)
        for key in ("wrong", UPLOAD, IA):
            self.assertEqual(self.post({"conversation_ids": [a]}, key=key)[0], 401)
        self.assertEqual(self.call("/delete", {"conversation_ids": [a]}, key="wrong", port=self.ask.server_port)[0], 401)
        self.assertEqual(self.db.execute("SELECT COUNT(*) FROM utterances").fetchone()[0], 2)
        self.assertEqual(self.post({"conversation_ids": [a, a, 999]}), (200, {"deleted": 1}))
        self.assertEqual(self.post({"conversation_ids": [a, 999]}), (200, {"deleted": 0}))
        self.assert_gone(["zebulon"], [a])
        self.assertIsNotNone(views.conversation(self.db, b))
        with mock.patch.object(deletion, "write_files", side_effect=OSError("PRIVATE")):
            self.assertEqual(self.post({"conversation_ids": [b]}), (503, {"error": "not deleted"}))
        self.assertNotIn("PRIVATE", self.log)
        self.assertIn("tournesol", "".join(self.files().values()))
        self.assertEqual(self.post({"conversation_ids": [b]}), (200, {"deleted": 0}))  # asking again repairs the files
        self.assert_gone(["tournesol"], [b])


class Journal(Base):
    def test_an_id_is_never_given_again(self):
        a = self.talk("zebulon", at(9))
        self.delete(a)
        b = self.talk("tournesol", at(15))
        self.assertGreater(b, a)
        self.assertIsNone(views.conversation(self.db, a))

    def test_deleted_audio_is_never_transcribed_again(self):
        a = self.talk("zebulon", at(9))
        with self.db:  # the tail still waiting, then another moment ten minutes later
            self.speech("tail1", at(9, 0, 50), at(9, 1))
            self.speech("tail2", at(9, 1, 40), at(9, 1, 50))
            self.speech("later", at(9, 11), at(9, 12))
        self.delete(a)
        self.assertEqual([r[0] for r in transcribe.waiting_regions(self.db, 0)], ["later"])
        self.assertEqual(views.day(self.db, DAY)["waiting_s"], 60)
        with self.db:  # analysed again with other cuts, and a late upload of the same moment
            self.db.execute("DELETE FROM speech WHERE path='20261127/zebulon.bseg'")
            self.speech("20261127/zebulon.bseg", at(9, 0, 1), at(9, 0, 15), a=1.0)
            self.speech("late", at(9, 1, 5), at(9, 1, 20))
        self.assertEqual([r[0] for r in transcribe.waiting_regions(self.db, 0)], ["later"])
        deletion.skip_deleted(self.db)
        self.assertEqual(views.day(self.db, DAY)["waiting_s"], 60)

    def test_deleted_while_whisper_or_the_summary_was_working(self):
        a = self.talk("zebulon", at(9))
        with self.db:
            self.speech("tail", at(9, 0, 40), at(9, 0, 50))
        group = transcribe.waiting_regions(self.db, 0)
        self.delete(a)
        transcribe.store(self.db, group, [{"start_ms": at(9, 0, 40), "end_ms": at(9, 0, 50), "text": "zebulonsuite",
                                           "lang": "fr", "uncertain": False, "audio_path": "tail"}], 10)
        self.assertEqual(self.db.execute("SELECT COUNT(*) FROM utterances").fetchone()[0], 0)

        b = self.talk("quasar", at(10))
        with self.db:
            self.db.execute("DELETE FROM summaries")

        def model(*_):
            self.delete(b)
            return {"choices": [{"message": {"content": json.dumps({"title": "quasar", "summary": "quasar", "tasks": []})}}]}
        with mock.patch.object(transcribe, "http", model), redirect_stdout(io.StringIO()):
            transcribe.summarise(self.db, at(23), flush=True)
        self.assert_gone(["quasar", "zebulon"], [a, b])
        with self.db:  # a service that was not restarted cannot save it either
            self.db.execute("INSERT OR REPLACE INTO summaries VALUES(?,?,?,?,1,1)", (b, "quasar", "quasar", "[]"))
        self.assertEqual(self.db.execute("SELECT COUNT(*) FROM summaries").fetchone()[0], 0)

    def test_new_speech_nearby_starts_another_conversation(self):
        a = self.talk("zebulon", at(9))
        self.delete(a)
        with self.db:
            self.speech("next", at(9, 0, 30), at(9, 0, 40))
        transcribe.store(self.db, transcribe.waiting_regions(self.db, 0), [
            {"start_ms": at(9, 0, 30), "end_ms": at(9, 0, 40), "text": "nouveau", "lang": "fr", "uncertain": False, "audio_path": "next"}], 10)
        self.assertGreater(self.db.execute("SELECT conversation_id FROM utterances").fetchone()[0], a)

    def test_embedding_of_a_deleted_line_does_not_reach_a_new_one(self):
        cid = journal.add_conversation(self.db, [{"start_ms": at(9), "end_ms": at(9) + 1, "text": "zebulon"}])

        def embed(texts, kind):
            with self.db:
                self.db.execute("UPDATE utterances SET text='autre' WHERE conversation_id=?", (cid,))
            journal.embed = lambda texts, kind: np.zeros((len(texts), 4), "float32")
            return np.ones((len(texts), 4), "float32")
        original = journal.embed
        self.addCleanup(setattr, journal, "embed", original)
        journal.embed = embed
        journal.index_missing(self.db)
        self.assertEqual(self.db.execute("SELECT embedding FROM utterances").fetchone()[0], bytes(16))


class Overview(Base):
    def test_one_conversation_of_a_block(self):
        a = self.talk("zebulon", at(9), todo=["secretzebulon"])
        b = self.talk("tournesol", at(9, 10), todo=["arroser"])
        with mock.patch.object(chapters, "PERIODS", (("Matin", 0, 24, 1),)):
            build(self.db)
        self.assertIn("zebulon", self.row()[1])
        self.assertEqual(self.delete(a), 1)
        block = self.blocks()[0]
        self.assertEqual((block["conversation_ids"], block["subjects"], block["tasks"], block["subject_ids"]),
                         ([b], ["sujet tournesol"], ["fr tache arroser"], [[b]]))
        self.assertEqual([p["element_indexes"] for p in block["points"]], [[0]])
        self.assertEqual((block["title"], block["recap"]), ("sujet tournesol", "sujet tournesol"))
        self.assert_gone(["zebulon", "secretzebulon"], [a])
        self.assertEqual(list(chapters.stale(self.db, TODAY)), [])
        self.delete(b)  # nothing left: no overview at all
        self.assertIsNone(self.row())
        self.assertNotIn(f"{DAY}.apercu.md", self.files())
        self.assertEqual(list(chapters.stale(self.db, TODAY)), [])

    def test_shared_subject_makes_the_night_redo_the_day(self):
        a, b = self.talk("zebulon", at(9)), self.talk("tournesol", at(9, 10))
        shared = lambda part, texts: ({"title": "x"}, [{"text": "zebulon et tournesol", "ids": [c["id"] for c, _ in part]}])
        with mock.patch.object(chapters, "PERIODS", (("Matin", 0, 24, 1),)), mock.patch(__name__ + ".asker", shared):
            build(self.db)
        self.delete(a)
        self.assertEqual((self.blocks()[0]["subjects"], self.blocks()[0]["conversation_ids"]), ([], [b]))
        self.assert_gone(["zebulon"], [a])
        self.assertEqual([d for d, _, _ in chapters.stale(self.db, TODAY)], [DAY])
        build(self.db)
        self.assert_gone(["zebulon"], [a])

    def test_day_already_stale_stays_stale_and_its_tasks_are_dropped(self):
        a = self.talk("zebulon", at(9), todo=["x"])
        self.talk("tournesol", at(20), todo=["y"])
        build(self.db)
        before = self.row()[0]
        self.talk("nouveau", at(15))
        self.delete(a)
        self.assertEqual(self.row()[0], before)
        self.assertEqual(len(list(chapters.stale(self.db, TODAY))), 1)

    def test_signature_with_an_activity_journal_and_a_partial_day(self):
        evidence = lambda day: reconcile.Evidence(day, [], [])
        with mock.patch.object(reconcile, "load", evidence):
            a = self.talk("zebulon", at(9))
            self.talk("tournesol", at(20))
            build(self.db)
            with self.db:
                self.db.execute("UPDATE day_overview SET signature=signature||'|partiel'")
            self.delete(a)
            self.assertTrue(self.row()[0].endswith("|partiel"))
            conversations = chapters.load(self.db, DAY)
            self.assertEqual(self.row()[0], chapters.signature(conversations, evidence(DAY)) + "|partiel")

    def test_nothing_deleted_comes_back_through_a_running_job(self):
        a = self.talk("zebulon", at(9))
        self.talk("tournesol", at(20))
        build(self.db)
        conversations = chapters.load(self.db, DAY)
        stale_blocks = self.blocks()

        def grouper(*_):
            self.delete(a)
        many = [dict(stale_blocks[0], elements=[{"text": f"zebulon {n}", "time_ms": at(9), "links": []} for n in range(8)])] + stale_blocks[1:]
        with self.db:
            self.db.execute("UPDATE day_overview SET blocks=?", (json.dumps(many),))
        with self.assertRaises(deletion.Changed), redirect_stdout(io.StringIO()), redirect_stderr(io.StringIO()):
            chapters.points_only(self.db, DAY, grouper=grouper)
        with self.assertRaises(deletion.Changed):
            chapters.save(self.db, DAY, conversations, stale_blocks)
        self.assert_gone(["zebulon"], [a])

    def test_a_reused_id_in_an_old_overview_is_not_deleted(self):
        a = self.talk("zebulon", at(9))
        build(self.db)
        with self.db:  # as when the song filter removes a whole conversation: SQLite reuses the id
            self.db.execute("DELETE FROM utterances")
            self.db.execute("DELETE FROM conversations")
            self.db.execute("DELETE FROM summaries")
        other = self.talk("tournesol", at(20, day=28))
        self.assertEqual(other, a)
        self.assertEqual(deletion.delete(("block", DAY, self.blocks()[0]["start_ms"])), 0)
        self.assertIsNotNone(views.conversation(self.db, other))


class BinAndTasks(Base):
    def snapshot(self):
        tables = ("conversations", "utterances", "summaries", "sent", "song_lines")
        data = {t: sorted(self.db.execute(f"SELECT * FROM {t}").fetchall()) for t in tables}
        data["overview"] = self.db.execute("SELECT day,signature,blocks FROM day_overview").fetchall()
        return data, self.files(), journal.search(self.db, "zebulon")

    def test_restore_puts_everything_back(self):
        a = self.talk("zebulon", at(9), todo=["z"])
        self.talk("tournesol", at(20))
        with self.db:
            self.speech("tail", at(9, 0, 40), at(9, 0, 50))
            self.db.execute("INSERT INTO song_lines(conversation_id,start_ms,end_ms,text) VALUES(?,?,?,'zebulonchanson')",
                            (a, at(9, 0, 5), at(9, 0, 6)))
        build(self.db)
        before = self.snapshot()
        deletion.delete(("block", DAY, at(9)))
        self.assertEqual(self.db.execute("SELECT COUNT(*) FROM song_lines").fetchone()[0], 0)
        self.assertEqual(transcribe.waiting_regions(self.db, 0), [])
        batch = self.db.execute("SELECT MAX(id) FROM deleted_batches").fetchone()[0]
        self.assertEqual(deletion.restore(batch), (1, []))
        self.assertEqual(self.snapshot(), before)
        self.assertEqual([r[0] for r in transcribe.waiting_regions(self.db, 0)], ["tail"])
        self.assertIsNone(deletion.restore(batch))
        self.assertEqual(self.db.execute("SELECT COUNT(*) FROM deleted_utterances").fetchone()[0], 0)

    def test_restoring_an_older_deletion_keeps_the_newer_one(self):
        a, b = self.talk("zebulon", at(9)), self.talk("quasar", at(15))
        self.talk("tournesol", at(20))
        build(self.db)
        self.delete(a)
        first = self.db.execute("SELECT MAX(id) FROM deleted_batches").fetchone()[0]
        self.delete(b)
        self.assertEqual(deletion.restore(first), (1, [DAY]))
        self.assertNotIn("quasar", self.row()[1] + "".join(self.files().values()))
        self.assertEqual(len(list(chapters.stale(self.db, TODAY))), 1)

    def test_command_line_prints_numbers_only(self):
        self.delete(self.talk("zebulon", at(9)))
        run = lambda *a: subprocess.run([sys.executable, str(HERE / "deletion.py"), *a], capture_output=True, text=True,
                                        env={**os.environ, "PYTHONPATH": os.pathsep.join(sys.path)})
        listed = run("list")
        self.assertIn("1 conversation(s)", listed.stdout)
        done = run("restore", "1")
        self.assertIn("restored: 1", done.stdout, done.stderr)
        self.assertNotIn("zebulon", listed.stdout + done.stdout)
        self.assertNotEqual(run("restore", "99").returncode, 0)
        self.assertNotEqual(run("restore", "x").returncode, 0)

    def test_waiting_task_gathers_its_context_again(self):
        a = self.talk("zebulon", at(9))
        (Path(TMP) / "task_publish_key").write_text("k" * 40)
        task = tasks.accept({"client_id": str(uuid.uuid4()), "request": "demande"})[1]["id"]
        state = lambda: tasks.connect().execute("SELECT payload, attempts FROM tasks WHERE id=?", (task,)).fetchone()
        lock = threading.Lock()
        quoted = lambda request: ([{"fact": "zebulon", "source": "recording", "time_paris": f"{DAY} 09:00"}], [])

        def during(request):
            self.delete(a)
            return quoted(request)
        with redirect_stdout(io.StringIO()):
            tasks.step(lock, gather=during)
            self.assertEqual(state(), (None, 0))  # not kept: it may quote what was just deleted
            b = self.talk("quasar", at(10))
            tasks.step(lock, gather=quoted)
            self.assertIn("zebulon", state()[0])
            self.delete(b)
        self.assertEqual(state(), (None, 0))


if __name__ == "__main__":
    unittest.main()
