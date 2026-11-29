import os, sys, tempfile, unittest
from pathlib import Path
sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "life"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
os.environ["DATA"] = tempfile.mkdtemp()
import store, life, agent, journal

life.PATH = Path(tempfile.mkdtemp()) / "life.db"
T = journal.day_bounds("2026-11-28")[0] + 20 * 3_600_000


class Life(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        db = store.connect(life.PATH)
        db.execute("INSERT INTO people VALUES('612345678','Camille Test','contacts')")
        for n in range(40):
            store.put(db, {"source": "whatsapp", "uid": str(n), "kind": "message", "start_ms": T + n * 1000, "thread": "Camille Test",
                           "person": "moi" if n % 2 else "Camille Test", "handle": "612345678", "text": f"message {n} " + "long " * 400})
        store.put(db, {"source": "calls", "uid": "c", "kind": "call", "start_ms": T, "handle": "612345678", "title": "Appel avec Camille Test"})
        store.put(db, {"source": "mail", "uid": "m", "kind": "email", "start_ms": T, "title": "Réunion budget", "text": "mardi"})
        db.commit()

    def test_search_filters_accents_and_small_answers(self):
        db = life.connect()
        self.assertEqual(life.search(db, "reunion")[0]["source"], "mail")
        self.assertEqual({r["source"] for r in life.search(db, person="camille", limit=500)}, {"whatsapp"})
        self.assertLessEqual(len(life.search(db, "message", limit=500)), life.MAX_RESULTS)
        self.assertTrue(all(len(r.get("text", "")) <= life.SNIPPET + 1 for r in life.search(db, "message")))
        self.assertEqual(life.search(db, '") OR NEAR('), [])

    def test_context_timeline_people_are_bounded(self):
        db = life.connect()
        mid = life.search(db, "20", source="whatsapp")[0]["id"]
        self.assertLessEqual(len(str(life.around(db, mid, 500, 500))), life.OUTPUT + 500)
        day = life.timeline(db, "2026-11-28", "19:00", "21:00")
        self.assertEqual(day["events"][0]["source"], "calls")
        self.assertEqual([g["count"] for g in day["groups"] if g["source"] == "whatsapp"], [40])
        self.assertEqual(life.people(db, "cami")[0]["handles"], ["612345678"])

    def test_only_citations_really_seen_are_kept(self):
        real = life.search(life.connect(), "budget")[0]["id"]
        out = agent.verify('{"answer": "a", "citations": ["%s", "L1"], "found": true}' % real, {real}, journal.connect())
        self.assertEqual((len(out["sources"]), out["rejected_citations"]), (1, 1))


if __name__ == "__main__":
    unittest.main()
