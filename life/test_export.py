import contextlib, io, json, os, sqlite3, stat, subprocess, sys, tempfile, time, unittest
from pathlib import Path
from unittest import mock
import export, fingerprint, freshen, settings, store, verify
from redact import redact, M


class Redaction(unittest.TestCase):
    def test_secrets_are_masked(self):
        for secret, text in [("sk-ant-abcdefghijklmnopqrstu", "key sk-ant-abcdefghijklmnopqrstu ok"),
                             ("hunter2xyz", "mot de passe : hunter2xyz"), ("abc123def", "https://example.com/a?token=abc123def&b=1"),
                             ("0123456789abcdef0123456789abcdef", "0123456789abcdef0123456789abcdef  avec id et mdp pour l'api"),
                             ("0f1e2d3c4b5a69788796a5b4c3d2e1f0", "https://calendar.google.com/calendar/ical/x%40example.com/private-0f1e2d3c4b5a69788796a5b4c3d2e1f0/basic.ics"),
                             ("sk_live_abcdefghijklmnop1234", "stripe sk_live_abcdefghijklmnop1234"),
                             ("wJalrXUtnFEMIK7MDENG", "AWS_SECRET_ACCESS_KEY=wJalrXUtnFEMIK7MDENG"), ("Zx9kQ2", "le mdp c'est Zx9kQ2"),
                             ("482913", "Votre code de vérification est 482913"), ("s3cretpw", "postgres://u:s3cretpw@host/db")]:
            self.assertNotIn(secret, redact(text), text)
            self.assertIn(M, redact(text))

    def test_normal_text_and_phone_numbers_stay(self):
        for text in ("On se voit à 18h30 au 12 rue de la Paix", "Appelle le +33 6 39 98 12 34", "Réunion jeudi 3, salle 204"):
            self.assertEqual(redact(text), text)


class Journal(unittest.TestCase):
    def test_same_number_same_person(self):
        self.assertEqual(export.digits("+33 6 39 98 12 34"), export.digits("06.39.98.12.34"))
        self.assertEqual(export.digits("33639981234@s.whatsapp.net"), export.digits("0639981234"))

    def test_google_calendar_file(self):
        ics = ("BEGIN:VEVENT\r\nUID:a\r\nDTSTART;TZID=Europe/Paris:20261103T140000\r\nSUMMARY:Dentiste\r\n  suite\r\n"
               "ATTENDEE;CN=\"Test: A\":mailto:a@example.com\r\nBEGIN:VALARM\r\nSUMMARY:alarme\r\nEND:VALARM\r\nEND:VEVENT\r\n")
        event = export.ics_events(ics)[0]
        self.assertEqual((event["SUMMARY"][1], event["PEOPLE"]), ("Dentiste suite", ["Test: A"]))
        self.assertEqual(export.ics_time(event["DTSTART"][1], event["DTSTART"][0])[0], 1793710800000)

    def test_imessage_rich_text(self):
        body = "salut ça va ?".encode()
        self.assertEqual(export.typedstream_text(b"..NSString\x01\x94\x84\x01+" + bytes([len(body)]) + body + b"\x86"), "salut ça va ?")

    def test_upsert_accumulates_without_duplicates_and_updates_search(self):
        db = store.connect(Path(tempfile.mkdtemp()) / "l.db")
        for text in ("pizza ce soir", "pizza ce soir", "sushi ce soir"):
            store.put(db, {"source": "whatsapp", "uid": "1", "kind": "message", "text": text})
        self.assertEqual(db.execute("SELECT COUNT(*) FROM items").fetchone()[0], 1)
        find = lambda q: len(db.execute("SELECT 1 FROM items_fts WHERE items_fts MATCH ?", (q,)).fetchall())
        self.assertEqual((find("pizza"), find("sushi")), (0, 1))


def journal(rows, name="l.db"):
    path = Path(tempfile.mkdtemp()) / name
    db = store.connect(path)
    for source, uid, start, text in rows:
        store.put(db, {"source": source, "uid": uid, "kind": "k", "start_ms": start, "text": text})
    db.commit()
    return db, path


ROWS = [("whatsapp", "1", 1000, "a"), ("whatsapp", "2", 2000, "é"), ("calendar", "x:1", 9_000_000, "b"),
        ("calendar", "google:y:", 3000, "c")]


class Fingerprint(unittest.TestCase):
    def test_per_source_counts_and_future_dates(self):
        f = fingerprint.fingerprint(journal(ROWS)[1], 5000)
        self.assertEqual({k: (v["count"], v["newest_ms"]) for k, v in f["sources"].items()},
                         {"whatsapp": (2, 2000), "calendar": (1, None), "google_calendar": (1, 3000)})

    def test_order_of_insertion_does_not_matter_but_any_change_does(self):
        a = fingerprint.fingerprint(journal(ROWS)[1], 5000)
        b = fingerprint.fingerprint(journal(ROWS[::-1])[1], 5000)
        self.assertEqual(a["sources"], b["sources"])
        changed = fingerprint.fingerprint(journal(ROWS[:1] + [("whatsapp", "2", 2000, "e")] + ROWS[2:])[1], 5000)
        verdict = verify.compare(a, changed)
        self.assertEqual((verdict["whatsapp"], verdict["calendar"], verdict["(file)"]), ("mismatch", "match", "mismatch"))
        missing = verify.compare(a, fingerprint.fingerprint(journal(ROWS[:2])[1], 5000))
        self.assertEqual(missing["google_calendar"], "mismatch")

    def test_runs_from_standard_input_as_on_the_server_and_prints_no_content(self):
        path = journal([("mail", "secret-uid", 1000, "secret-text")])[1]
        before = path.read_bytes()
        done = subprocess.run([sys.executable, "-I", "-", str(path), "5000"], input=Path(fingerprint.__file__).read_text(),
                              capture_output=True, text=True, check=True)
        self.assertEqual(json.loads(done.stdout), fingerprint.fingerprint(path, 5000))
        self.assertNotIn("secret", done.stdout)
        self.assertEqual(path.read_bytes(), before)

    def test_unreachable_server_is_unverified(self):
        fake = lambda *a, **k: subprocess.CompletedProcess(a, 255, "", "")
        self.assertEqual(verify.remote_fingerprint("/x", 1, host="test.invalid", run=fake, sleep=lambda s: None),
                         (None, "ssh_exit_255"))


class Verdicts(unittest.TestCase):
    good = {"read": 10, "newest_ms": 5000, "errors": 0}
    probe = {"rows": 10, "newest_ms": 5000}

    def check(self, before=probe, after=probe, run="ok", known=10, missing=0, unread=0, **changes):
        return verify.evaluate(run, before, after, {**self.good, **changes}, known, missing, unread)[0]

    def test_complete_source(self):
        self.assertEqual(self.check(), [])

    def test_half_read_lagging_unreadable_empty(self):
        self.assertIn("half_read:7/10", self.check(read=7))
        self.assertEqual(self.check(newest_ms=1000), ["newest_source_item_not_read"])
        self.assertEqual(self.check(errors=2), ["unreadable:2"])
        self.assertEqual(self.check(missing=1), ["missing_from_journal:1"])
        self.assertEqual(self.check(unread=3, before={"rows": 10, "files": set()}), ["files_not_read:3"])
        self.assertEqual(self.check(before=None, after=None, read=0, newest_ms=None), ["source_now_empty"])
        self.assertEqual(self.check(run="failed"), ["source_failed"])

    def test_rows_deleted_during_the_export_are_not_an_error(self):
        self.assertEqual(self.check(read=9, newest_ms=4000, after={"rows": 9, "newest_ms": 4000}), [])

    def test_a_source_without_comparison_says_so(self):
        self.assertEqual(verify.evaluate("ok", None, None, {"read": 3}, 3, 0), ([], ["source_not_compared"]))

    def test_newest_ignores_future_dates_and_reads_nanoseconds(self):
        db = sqlite3.connect(":memory:")
        db.execute("CREATE TABLE m(date)")
        now = 1_800_000_000
        db.executemany("INSERT INTO m VALUES(?)", [((now - 100 - 978307200) * 10**9,), ((now + 10**8 - 978307200) * 10**9,)])
        self.assertEqual(verify.count_newest(db, "m", "date", now=now), (2, (now - 100) * 1000))

    def test_mail_index_without_file(self):
        root = Path(tempfile.mkdtemp())
        (root / "V10/MailData").mkdir(parents=True)
        (root / "V10/a.mbox").mkdir()
        (root / "V10/a.mbox/1.partial.emlx").write_text("x")
        db = sqlite3.connect(root / "V10/MailData/Envelope Index")
        db.execute("CREATE TABLE messages(date_received, deleted)")
        now = int(time.time())
        db.executemany("INSERT INTO messages VALUES(?,?)", [(now - 100, 0), (now - 50, 0), (now - 10, 1)])
        db.commit()
        p = verify.probe_mail(root, export.ro)
        self.assertEqual((p["rows"], p["index_rows"], p["index_without_file"], p["index_without_file_7d"], p["received_ms"]),
                         (1, 2, 1, 1, (now - 50) * 1000))


class Run(unittest.TestCase):
    def pipeline(self, source, remote_change=None, upload=True):
        """The real export -> status -> proof chain on a synthetic source and a fake server."""
        out = Path(tempfile.mkdtemp())
        db = store.connect(out / "life.db")
        server = out / "server.db"
        sent = []

        def fake_rsync(path, name, attempts=3):
            sent.append(name)
            if name == "life.db":
                server.write_bytes(Path(path).read_bytes())
                if remote_change:
                    other = sqlite3.connect(server)
                    other.execute(remote_change)
                    other.commit()
                    other.close()
            return upload

        with mock.patch.multiple(export, OUT=out, SOURCES=[source], rsync=fake_rsync), \
             mock.patch.object(verify, "probe", lambda label, env: {"rows": 2, "newest_ms": 2000, "received_ms": 2000}), \
             mock.patch.object(verify, "remote_fingerprint", lambda p, now, **k: (fingerprint.fingerprint(server, now), None)), \
             contextlib.redirect_stdout(io.StringIO()) as log:
            report, status = {}, {}
            export.export(db, None, report)
            status["sources"] = export.source_status(db, report)
            code = export.finish(status, export.sync(db, status), True)
        saved = out / "sync_status.json"
        self.assertEqual(stat.S_IMODE(os.stat(saved).st_mode), 0o600)
        self.assertEqual(sent, ["life.db", "sync_status.json"])
        self.assertFalse((out / "upload.db").exists())
        self.assertNotIn("PRIVATE", log.getvalue() + saved.read_text())
        return code, json.loads(saved.read_text())

    @staticmethod
    def source(rows, fail=False):
        def calls(db, names):
            for uid in range(rows):
                export.saw("calls", 1000 * (uid + 1))
                export.put(db, {"source": "calls", "uid": f"PRIVATE{uid}", "kind": "call", "start_ms": 1000 * (uid + 1),
                                "text": "PRIVATE"})
            if fail:
                raise RuntimeError("PRIVATE")
            return rows
        return calls

    def test_success(self):
        code, status = self.pipeline(self.source(2))
        entry = status["sources"]["calls"]
        self.assertEqual((code, entry["server"], entry["journal_count"], entry["server_count"], entry["problems"]),
                         (0, "match", 2, 2, []))

    def test_server_difference_half_read_failed_source_and_failed_upload_exit_non_zero(self):
        code, status = self.pipeline(self.source(2), remote_change="DELETE FROM items WHERE uid='PRIVATE1'")
        self.assertEqual((code, status["sources"]["calls"]["server"], status["ok"]), (1, "mismatch", False))
        code, status = self.pipeline(self.source(1))
        self.assertEqual((code, status["failed_sources"], status["server_equals_mac"]["ok"]), (1, ["calls"], True))
        code, status = self.pipeline(self.source(2, fail=True))
        self.assertEqual((code, status["sources"]["calls"]["error_type"]), (1, "RuntimeError"))
        self.assertEqual(self.pipeline(self.source(2), upload=False)[0], 1)

    def test_second_run_does_not_collide(self):
        path = Path(tempfile.mkdtemp()) / "lock"
        first = export.acquire(path)
        self.assertIsNotNone(first)
        self.assertIsNone(export.acquire(path))
        first.close()
        self.assertIsNotNone(export.acquire(path))


class Settings(unittest.TestCase):
    def test_defaults_send_nothing_and_read_no_notes(self):
        c = settings.load({}, Path(tempfile.mkdtemp()) / "config.json")
        self.assertEqual((c["ssh"], c["vault"], c["git_authors"], c["remote_dir"]), ("", "", "", "/var/lib/mnemo-life"))
        self.assertIsNone(settings.folder(c["vault"]))
        self.assertEqual(settings.folder(c["zoom"], "/h"), Path("/h/Documents/Zoom"))

    def test_environment_wins_over_the_file_and_unsafe_values_are_refused(self):
        path = Path(tempfile.mkdtemp()) / "config.json"
        path.write_text(json.dumps({"ssh": "user@host.invalid", "vault": "/notes"}))
        c = settings.load({"MNEMO_VAULT": "", "MNEMO_GIT_SKIP": "a, b"}, path)
        self.assertEqual((c["ssh"], c["vault"], c["git_skip"]), ("user@host.invalid", "", ["a", "b"]))
        for variable, value in [("MNEMO_SSH", "-oProxyCommand=x"), ("MNEMO_SSH", "a b"), ("MNEMO_REMOTE_DIR", "/x;id"),
                                ("MNEMO_HEALTH_PATH", "")]:
            with self.assertRaises(settings.Invalid):
                settings.load({variable: value}, path)
        path.write_text('{"sssh": "typo"}')
        with self.assertRaises(settings.Invalid):
            settings.load({}, path)

    def test_without_destination_nothing_runs(self):
        refuse = mock.Mock(side_effect=AssertionError("must not run"))
        with mock.patch.object(export, "SSH", ""), mock.patch.object(export.subprocess, "run", refuse):
            self.assertFalse(export.rsync("/x", "life.db"))
        with mock.patch.object(settings, "load", lambda: {"ssh": ""}):
            self.assertEqual(verify.remote_fingerprint("/x", 1, run=refuse), (None, "no_destination"))
        for destination, expected in [("", False), ("test.invalid", True)]:
            sent = []
            with mock.patch.multiple(export, OUT=Path(tempfile.mkdtemp()), SSH=destination, export=lambda *a: [],
                                     reredact=lambda db: None, source_status=lambda *a: {}, arrivals=lambda *a: None,
                                     sync=lambda db, status, send: sent.append(send) or True, finish=lambda *a: 0), \
                 mock.patch.object(export.sys, "argv", ["export.py", "--no-open"]), \
                 mock.patch.object(export.subprocess, "Popen"), mock.patch("builtins.print"), \
                 self.assertRaises(SystemExit):
                export.main()
            self.assertEqual(sent, [expected])

    def test_unset_folder_source_is_not_run(self):
        db = store.connect(Path(tempfile.mkdtemp()) / "l.db")
        with mock.patch.multiple(export, VAULT=None, SOURCES=[export.obsidian]), mock.patch("builtins.print"):
            report = {}
            self.assertEqual((export.export(db, None, report), report), ([], {}))

    def test_only_the_users_commits(self):
        own = export.own_commit
        self.assertTrue(own("A", "me@example.com", "me@example.com", ""))
        self.assertFalse(own("A", "other@example.com", "me@example.com", ""))
        self.assertFalse(own("A", "", "", ""))
        self.assertTrue(own("Jane Doe", "other@example.com", "me@example.com", "jane ?doe"))


class Freshen(unittest.TestCase):
    def test_running_apps_are_left_alone_and_absent_apps_do_not_fail(self):
        calls = []

        def run(command, **kwargs):
            calls.append(command)
            if command[0].endswith("pgrep"):
                return subprocess.CompletedProcess(command, 0 if command[-1] == "Notes" else 1)
            if command[-1] == "Gone":
                return subprocess.CompletedProcess(command, 1)
            if command[-1] == "Slow":
                raise subprocess.TimeoutExpired(command, 60)
            return subprocess.CompletedProcess(command, 0)
        self.assertEqual(freshen.open_apps(("Notes", "Mail", "Gone", "Slow"), run),
                         {"Notes": "already running", "Mail": "opened", "Gone": "not opened", "Slow": "not opened"})
        self.assertIn(["/usr/bin/open", "-g", "-j", "-a", "Mail"], calls)
        self.assertNotIn(["/usr/bin/open", "-g", "-j", "-a", "Notes"], calls)

    def wait(self, change_until):
        now = [0]
        return freshen.wait_quiet({"mail": "m", "notes": "n"}, clock=lambda: now[0],
                                  sleep=lambda s: now.__setitem__(0, now[0] + s),
                                  read=lambda p: min(now[0], change_until) if p == "m" else 0)

    def test_wait_is_bounded(self):
        self.assertEqual(self.wait(0), {"waited_s": 60, "settled": True, "changed": [], "still_changing": []})
        self.assertEqual((self.wait(100)["waited_s"], self.wait(100)["settled"]), (145, True))
        self.assertEqual(self.wait(10**6), {"waited_s": 240, "settled": False, "changed": ["mail"], "still_changing": ["mail"]})


if __name__ == "__main__":
    unittest.main()
