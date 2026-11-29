#!/usr/bin/env python3
import json, os, sqlite3, tempfile, time, unittest
from pathlib import Path
import health

NOW = 1_795_900_000.0
H, M = 3600, 60


def u(**kw):
    return {"load": "loaded", "active": "active", "sub": "running", "result": "success", "restarts": 0, "last_trigger": None, **kw}


def status(at=NOW - H, ok=True, **kw):
    return {"ok": ok, "partial_run": None, "finished_at": health.iso(at), "failed_sources": [],
            "server_equals_mac": {"ok": True, "uploaded": True, "error": None}, "sources": {"mail": {"mac_received_ms": 1_000_000}}, **kw}


def voice(**kw):
    return {"last_segment_at": None, "vad_waiting": 0, "vad_oldest": None, "vad_last_done": None, "vad_errors": 0,
            "transcription_enabled": True, "stt_waiting": 0, "stt_oldest": None, "stt_last_sent": None,
            "stt_error_lines": 0, "quota_wait": False, **kw}


def facts(now=NOW, **kw):
    return {"services": {**{n: u() for n in health.SERVICES}, "mnemo-songfilter": u(load="not-found", active="inactive")},
            "overview": {"timer": u(sub="waiting", last_trigger=now - H), "service": u(active="inactive", sub="dead")},
            "export": status(now - H), "voice": voice(), "spotify": {"connected": True, "errors": 0, "refused": 0},
            "muse": {"pending": 0, "stuck": 0, "oldest": None}, "disk": {"free": 10 ** 12}, **kw}


class Case(unittest.TestCase):
    def codes(self, report):
        return [p["code"] for p in report["problems"]]

    def run_checks(self, *steps):
        memory, out = {}, None
        for now, f in steps:
            out, memory = health.evaluate(f, memory, now)
        return out

    def one(self, **kw):
        return self.codes(self.run_checks((NOW, facts(**kw))))


class Export(Case):
    def test_all_fine_even_with_silence(self):
        self.assertEqual(self.one(), [])

    def test_failures_are_told_apart(self):
        for extra, code in [({"crashed": "OSError"}, "export_crashed"), ({"failed_sources": ["mail"]}, "export_sources"),
                            ({"server_equals_mac": {"ok": False, "uploaded": False}}, "export_upload"),
                            ({"server_equals_mac": {"ok": False, "uploaded": True, "error": "ssh_exit_255"}}, "export_unverified"),
                            ({"server_equals_mac": {"ok": False, "uploaded": True, "error": None}}, "export_mismatch"),
                            ({}, "export_failed")]:
            self.assertEqual(self.one(export=status(ok=False, **extra)), [code])

    def test_sleeping_mac_has_grace_then_is_late_not_failed(self):
        ran = status(NOW)
        self.assertEqual(self.codes(self.run_checks((NOW, facts(export=ran)),
                                                    (NOW + 20.5 * H, facts(NOW + 20.5 * H, export=ran)))), [])
        late = self.run_checks((NOW, facts(export=ran)), (NOW + 22 * H, facts(NOW + 22 * H, export=ran)))
        self.assertEqual(self.codes(late), ["export_late"])

    def test_failure_survives_a_good_partial_run_until_a_good_full_one(self):
        bad = facts(export=status(ok=False, failed_sources=["notes"]))
        partial = facts(export=status(partial_run=["mail"]))
        self.assertEqual(self.codes(self.run_checks((NOW, bad), (NOW + 60, partial))), ["export_sources"])
        self.assertEqual(self.codes(self.run_checks((NOW, bad), (NOW + 60, facts()))), [])

    def test_failed_runs_become_late_too_and_since_is_kept(self):
        bad = status(ok=False, crashed="X")
        out = self.run_checks((NOW, facts(export=status(NOW))), (NOW + H, facts(NOW + H, export=bad)),
                              (NOW + 22 * H, facts(NOW + 22 * H, export=bad)))
        self.assertEqual(self.codes(out), ["export_crashed", "export_late"])
        self.assertEqual(out["problems"][0]["since"], health.iso(NOW + H))
        self.assertEqual(out["info"]["export"]["last_success_at"], health.iso(NOW))

    def test_unreadable_status_waits_one_check_and_lateness_still_counts(self):
        broken = facts(export={"check_error": "FileNotFoundError"})
        self.assertEqual(self.one(export={"check_error": "FileNotFoundError"}), [])
        self.assertEqual(self.codes(self.run_checks((NOW, broken), (NOW + 5 * M, broken))), ["check_failed:export"])
        self.assertIn("export_late", self.codes(self.run_checks((NOW, broken), (NOW + 22 * H, broken))))

    def test_old_sources_are_information_only(self):
        out = self.run_checks((NOW, facts()))
        self.assertEqual((out["state"], out["info"]["export"]["sources"]["mail"]), ("ok", health.iso(1000)))


class Services(Case):
    def down(self, name="bracelet-web", **kw):
        f = facts()
        f["services"][name] = u(**{"active": "inactive", **kw})
        return f

    def test_a_restart_is_not_an_outage_but_two_checks_are(self):
        self.assertEqual(self.codes(self.run_checks((NOW, self.down()))), [])
        self.assertEqual(self.codes(self.run_checks((NOW, self.down()), (NOW + 5 * M, facts()), (NOW + 10 * M, self.down()))), [])
        self.assertEqual(self.codes(self.run_checks((NOW, self.down()), (NOW + 5 * M, self.down()))), ["service_down:bracelet-web"])

    def test_optional_unit_matters_only_if_it_exists(self):
        f = self.down("mnemo-songfilter")
        self.assertEqual(self.codes(self.run_checks((NOW, f), (NOW + 5 * M, f))), ["service_down:mnemo-songfilter"])

    def test_crash_loop_that_looks_active(self):
        steps = []
        for i, n in enumerate((0, 2, 4)):
            f = facts()
            f["services"]["bracelet-ask"] = u(restarts=n)
            steps.append((NOW + i * 5 * M, f))
        self.assertEqual(self.codes(self.run_checks(*steps)), ["service_restarting:bracelet-ask"])

    def test_a_failed_check_does_not_close_an_open_problem(self):
        broken = {**facts(), "services": {"check_error": "RuntimeError"}}
        out = self.run_checks((NOW, self.down()), (NOW + 5 * M, self.down()), (NOW + 10 * M, broken), (NOW + 15 * M, broken))
        self.assertEqual(self.codes(out), ["check_failed:services", "service_down:bracelet-web"])


class Voice(Case):
    def test_waiting_without_progress(self):
        self.assertEqual(self.one(voice=voice(stt_waiting=3, stt_oldest=NOW - 10 * M)), [])
        self.assertEqual(self.one(voice=voice(stt_waiting=3, stt_oldest=NOW - H)), ["transcription_stalled"])
        self.assertEqual(self.one(voice=voice(vad_waiting=3, vad_oldest=NOW - H)), ["vad_stalled"])

    def test_a_backlog_that_moves_is_fine_for_six_hours(self):
        self.assertEqual(self.one(voice=voice(stt_waiting=500, stt_oldest=NOW - 2 * H, stt_last_sent=NOW - M)), [])
        self.assertEqual(self.one(voice=voice(stt_waiting=500, stt_oldest=NOW - 7 * H, stt_last_sent=NOW - M)),
                         ["transcription_stalled"])

    def test_errors_and_transcription_off(self):
        self.assertEqual(self.one(voice=voice(vad_errors=1, stt_error_lines=3)), ["transcription_errors", "vad_errors"])
        self.assertEqual(self.one(voice=voice(stt_error_lines=2)), [])
        self.assertEqual(self.one(voice=voice(transcription_enabled=False, stt_oldest=NOW - 9 * H)), [])

    def test_collection_from_files_and_database(self):
        data = Path(tempfile.mkdtemp())
        (data / "segments/20261129").mkdir(parents=True)
        for name, age in [("done", 2 * H), ("new", 2 * H), ("bad", 2 * H), ("fresh", 0)]:
            p = data / f"segments/20261129/{name}.bseg"
            p.write_bytes(b"x")
            os.utime(p, (NOW - age, NOW - age))
        db = sqlite3.connect(data / "bracelet.db")
        db.executescript("CREATE TABLE segments(path TEXT,start_ms INTEGER,status TEXT,processed_at REAL);"
                         "CREATE TABLE speech(path TEXT,a REAL);CREATE TABLE sent(path TEXT,a REAL,sent_at REAL);")
        db.executemany("INSERT INTO segments VALUES(?,?,?,?)",
                       [("20261129/done.bseg", 5000, "vad_done", NOW - H), ("20261129/bad.bseg", None, "error", NOW)])
        db.executemany("INSERT INTO speech VALUES(?,?)", [("20261129/done.bseg", 1.0), ("20261129/done.bseg", 2.0)])
        db.execute("INSERT INTO sent VALUES('20261129/done.bseg',1.0,?)", (NOW - 40 * M,))
        db.commit()
        (data / "transcribe.json").write_text('{"enabled_since_ms": 0}')
        v = health.collect_voice(data, NOW, ["erreur, nouvel essai dans 2 min: X: y", "attente 900 s (daily quota)", "transcrit: 1"])
        self.assertEqual((v["vad_waiting"], v["vad_errors"], v["stt_waiting"], v["stt_oldest"], v["stt_error_lines"], v["quota_wait"]),
                         (2, 1, 1, NOW - H, 1, True))
        self.assertEqual(v["vad_oldest"], NOW - 2 * H)


class Others(Case):
    def test_overview(self):
        def f(**service):
            return facts(overview={"timer": u(last_trigger=NOW - H), "service": u(**{"active": "inactive", "sub": "dead", **service})})
        first = f(active="activating", sub="auto-restart", result="exit-code", restarts=1)
        again = f(active="activating", sub="auto-restart", result="exit-code", restarts=2)
        running = f(active="activating", sub="start", restarts=2)
        self.assertEqual(self.codes(self.run_checks((NOW, first))), [])
        self.assertEqual(self.codes(self.run_checks((NOW, again), (NOW + M, running))), ["overview_failed"])
        self.assertEqual(self.codes(self.run_checks((NOW, again), (NOW + M, f()))), [])
        self.assertEqual(self.codes(self.run_checks((NOW, f(active="failed", result="exit-code")))), ["overview_failed"])
        missed = facts(overview={"timer": u(last_trigger=NOW - 17 * H), "service": u(active="inactive")})
        self.assertEqual(self.codes(self.run_checks((NOW, missed))), ["overview_missed"])

    def test_features_that_are_not_installed_are_not_problems(self):
        absent = {"absent": True}
        f = facts(export=absent, overview=absent, spotify=absent)
        for name in health.OPTIONAL:
            f["services"][name] = u(load="not-found", active="inactive")
        self.assertEqual(self.codes(self.run_checks((NOW, f), (NOW + 30 * H, f))), [])
        self.assertEqual(health.collect_export(Path(tempfile.mkdtemp()) / "sync_status.json"), absent)

    def test_spotify_muse_disk(self):
        self.assertEqual(self.one(spotify={"connected": True, "errors": 2, "refused": 0}), [])
        self.assertEqual(self.one(spotify={"connected": True, "errors": 3, "refused": 0}), ["spotify_errors"])
        self.assertEqual(self.one(spotify={"connected": True, "errors": 6, "refused": 6}), ["spotify_token"])
        self.assertEqual(self.one(spotify={"connected": False, "errors": 0, "refused": 0}), ["spotify_token"])
        self.assertEqual(self.one(muse={"pending": 1, "stuck": 1, "oldest": 1}), ["muse_stuck"])
        self.assertEqual(self.one(disk={"free": 1}), ["disk_full"])

    def test_log_lines_are_counted_and_never_repeated(self):
        config = Path(tempfile.mkdtemp()) / "spotify.json"
        config.write_text('{"refresh_token": "SECRET"}')
        s = health.collect_spotify(config, ["Spotify 400: b'{\"error\":\"invalid_grant\"} PRIVATE'", "erreur URLError: PRIVATE", "Started"])
        self.assertEqual(s, {"connected": True, "errors": 2, "refused": 1})
        broken = health.collect({"muse": lambda: (_ for _ in ()).throw(ValueError("PRIVATE"))})
        self.assertNotIn("PRIVATE", json.dumps(broken))

    def test_muse_collection(self):
        data = Path(tempfile.mkdtemp())
        db = sqlite3.connect(data / "tasks.db")
        db.execute("CREATE TABLE tasks(state TEXT, created REAL)")
        db.executemany("INSERT INTO tasks VALUES(?,?)", [("pending", NOW - H), ("pending", NOW - M), ("published", 0)])
        db.commit()
        self.assertEqual(health.collect_muse(data, NOW), {"pending": 2, "stuck": 1, "oldest": NOW - H})

    def test_systemctl_output(self):
        out = health.unit("x", lambda c: "LoadState=loaded\nActiveState=active\nSubState=waiting\nResult=success\n"
                                         "LastTriggerUSec=Sun 2026-11-29 08:20:43 UTC\n")
        self.assertEqual((out["restarts"], health.iso(out["last_trigger"])), (0, "2026-11-29T08:20:43Z"))


class Report(unittest.TestCase):
    def test_stale_missing_or_broken_status_is_a_problem(self):
        folder = Path(tempfile.mkdtemp())
        path = folder / "health.json"
        codes = lambda now: [p["code"] for p in health.report(path, now)["problems"]]
        self.assertEqual(codes(NOW), ["health_stale"])
        path.write_text("{broken")
        self.assertEqual(codes(NOW), ["health_stale"])
        result, _ = health.check(folder, NOW, {"disk": lambda: {"free": 10 ** 12}, "export": lambda: status(NOW)})
        self.assertEqual((result["state"], codes(NOW + 19 * M), codes(NOW + 21 * M)), ("ok", [], ["health_stale"]))
        self.assertEqual(health.report(path, NOW + 21 * M)["problems"][0]["message"], "The health check is no longer running")
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)

    def test_dry_run_writes_nothing(self):
        folder = Path(tempfile.mkdtemp())
        health.check(folder, NOW, {"disk": lambda: {"free": 1}}, write=False)
        self.assertEqual(list(folder.iterdir()), [])


if __name__ == "__main__":
    unittest.main()
