import json, subprocess, tempfile, unittest
from pathlib import Path
from unittest import mock
import export, health_watch as w, notify

NOW = 1_795_900_000.0
M, H = 60, 3600


def iso(t):
    return w.dt.datetime.fromtimestamp(t, w.dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def server(*codes, at=NOW):
    return {"checked_at": iso(at), "problems": [{"code": c, "message": c} for c in codes]}


GOOD = {"ok": True, "finished_at": iso(NOW - H), "server_equals_mac": {"ok": True}}


class Notify(unittest.TestCase):
    def test_once_per_problem_per_day_and_retried_if_refused(self):
        folder, shown = Path(tempfile.mkdtemp()), []
        send = lambda title, text: shown.append(text) or True
        self.assertEqual(notify.notify_once(folder, [("a", "A")], "d1", lambda *a: False), [])
        self.assertEqual(notify.notify_once(folder, [("a", "A")], "d1", send), ["a"])
        self.assertEqual(notify.notify_once(folder, [("a", "A"), ("b", "B")], "d1", send), ["b"])
        self.assertEqual(notify.notify_once(folder, [("a", "A")], "d1", send), [])
        self.assertEqual(notify.notify_once(folder, [("a", "A")], "d2", send), ["a"])
        self.assertEqual(shown, ["A", "B", "A"])

    def test_texts_are_arguments_never_script(self):
        calls = []
        notify.show("T", 'x" & do shell script "id', lambda c, **k: calls.append(c) or subprocess.CompletedProcess(c, 0))
        self.assertEqual(calls[0][-2:], ['x" & do shell script "id', "T"])
        self.assertNotIn("do shell", " ".join(calls[0][:-2]))

    def test_same_codes_as_the_server(self):
        import sys
        sys.path.append(str(Path(__file__).resolve().parent.parent / "server/pipeline/agent"))
        import health
        for status in ({"crashed": "X"}, {"failed_sources": ["mail"]}, {},
                       {"server_equals_mac": {"ok": False, "uploaded": False}},
                       {"server_equals_mac": {"ok": False, "uploaded": True}},
                       {"server_equals_mac": {"ok": False, "uploaded": True, "error": "e"}}):
            self.assertEqual(notify.export_failures(status), health.export_failures(status))

    def test_export_announces_only_failed_uploading_runs_and_survives_a_broken_notifier(self):
        for code, argv, expected in [(0, [], 0), (1, [], 1), (1, ["--no-upload"], 0)]:
            seen = []
            with mock.patch.multiple(export, OUT=Path(tempfile.mkdtemp()), SSH="test.invalid", rsync=lambda *a, **k: True,
                                     export=lambda *a: [], reredact=lambda db: None,
                                     source_status=lambda *a: {}, sync=lambda *a: True, arrivals=lambda *a: None,
                                     finish=lambda *a: code, announce=lambda s: seen.append(s)), \
                 mock.patch.object(export.sys, "argv", ["export.py", "--no-open", *argv]), \
                 mock.patch.object(export.subprocess, "Popen"), mock.patch("builtins.print"), \
                 self.assertRaises(SystemExit) as stop:
                export.main()
            self.assertEqual((stop.exception.code, len(seen)), (code, expected))
        with mock.patch.object(notify, "notify_once", side_effect=OSError), mock.patch("builtins.print"):
            export.announce({})


class Watch(unittest.TestCase):
    def judge(self, steps, local=GOOD, exporting=False):
        memory = {}
        for now, remote in steps:
            out = [c for c, _ in w.judge(remote, local, exporting, memory, now)]
        return out

    def test_server_problems_and_stale_status(self):
        self.assertEqual(self.judge([(NOW, server())]), [])
        self.assertEqual(self.judge([(NOW, server("muse_stuck"))]), ["muse_stuck"])
        self.assertEqual(self.judge([(NOW + 21 * M, server("muse_stuck"))]), ["health_stale"])
        self.assertEqual(self.judge([(NOW, {})]), ["health_stale"])

    def test_late_needs_confirmation_after_a_wake(self):
        old = {"ok": True, "finished_at": iso(NOW - 30 * H), "server_equals_mac": {"ok": True}}
        late = lambda now: (now, server("export_late", at=now))
        self.assertEqual(self.judge([late(NOW)], old), [])
        self.assertEqual(self.judge([late(NOW), late(NOW + 30 * M)], old), ["export_late"])
        self.assertEqual(self.judge([late(NOW), late(NOW + 30 * M)], old, exporting=True), [])
        self.assertEqual(self.judge([late(NOW), late(NOW + 30 * M)], GOOD), [])  # done here, server not rechecked yet
        self.assertEqual(self.judge([late(NOW), late(NOW + 10 * H)], old), [])  # slept in between

    def test_unreachable_only_after_hours_of_awake_checks(self):
        self.assertEqual(self.judge([(NOW + i * 30 * M, None) for i in range(6)]), [])
        self.assertEqual(self.judge([(NOW + i * 30 * M, None) for i in range(7)]), ["server_unreachable"])
        self.assertEqual(self.judge([(NOW + i * 2 * H, None) for i in range(9)]), [])

    def test_local_failure_is_seen_without_the_server(self):
        self.assertEqual(self.judge([(NOW, None)], {"ok": False, "crashed": "X"}), ["export_crashed"])

    def test_without_destination_the_server_is_not_contacted(self):
        out = Path(tempfile.mkdtemp())
        (out / "sync_status.json").write_text(json.dumps({"ok": False, "crashed": "X"}))
        refuse = mock.Mock(side_effect=AssertionError("must not run"))
        with mock.patch.multiple(w, OUT=out, SSH="", fetch=refuse, export_running=refuse), \
             mock.patch.object(w.sys, "argv", ["health_watch.py", "--dry-run"]), mock.patch("builtins.print") as printed:
            w.main()
        self.assertIn("export_crashed", printed.call_args[0][0])

    def test_fetch(self):
        answer = lambda code, out: lambda c, **k: subprocess.CompletedProcess(c, code, out, "")
        self.assertEqual((w.fetch(answer(0, "{}")), w.fetch(answer(255, "")), w.fetch(answer(0, "junk"))), ({}, None, None))


if __name__ == "__main__":
    unittest.main()
