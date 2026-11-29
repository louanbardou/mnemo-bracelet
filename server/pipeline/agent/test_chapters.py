import datetime as dt, io, json, os, tempfile, unittest
from contextlib import redirect_stderr, redirect_stdout
from pathlib import Path
from unittest import mock
os.environ["DATA"] = tempfile.mkdtemp()
os.environ["LIFE_DIR"] = os.environ["DATA"]  # nor the real Spotify journal
os.environ["LIFE_DB"] = os.path.join(os.environ["DATA"], "absent", "life.db")  # never the real journal
import chapters, journal, reconcile, transcribe

journal.DATA = Path(os.environ["DATA"])


def at(hour, minute=0, day=28):
    return int(dt.datetime(2026, 11, day, hour, minute, tzinfo=journal.PARIS).timestamp() * 1000)


def conv(i, hour, minute=0, text="bla " * 100, keep=True, tasks=()):
    return {"id": i, "start_ms": at(hour, minute), "end_ms": at(hour, minute) + 30_000, "text": text, "keep": keep, "tasks": list(tasks)}


def tiny(subjects, calls=None, known_names=()):
    return "Titre " * 20, ", ".join(subjects) * 20


def fake(part, tasks):
    ids = [c["id"] for c, _ in part if c["keep"]]
    data = {"title": "T", "subjects": [{"text": f"sujet {i}", "ids": [i]} for i in ids], "tasks_fr": ["fr " + t for t in tasks]}
    return data, chapters.check(data, part)


class Blocks(unittest.TestCase):
    def test_at_most_eight_with_quotas_and_nothing_lost(self):
        convs = [conv(n, n // 2, 30 * (n % 2)) for n in range(48)]
        blocks = chapters.time_blocks(convs)
        names = [p for p, _ in blocks]
        self.assertEqual([names.count(p) for p in ("Nuit", "Matin", "Après-midi", "Soir")], [1, 2, 2, 3])
        self.assertEqual([c["id"] for _, g in blocks for c in g], list(range(48)))

    def test_quiet_day_has_fewer_blocks(self):
        self.assertEqual(len(chapters.time_blocks([conv(1, 9)])), 1)

    def test_split_balances_text(self):
        groups = chapters.split([conv(n, 18, n) for n in range(30)], 3)
        self.assertEqual([len(g) for g in groups], [10, 10, 10])

    def test_long_text_is_read_entirely(self):
        text = "".join(str(i % 10) for i in range(30_000))
        pieces = chapters.parts([conv(1, 9, text=text)])
        self.assertEqual("".join(t for p in pieces for _, t in p), text)
        self.assertTrue(all(sum(len(t) for _, t in p) <= chapters.PART_CHARS for p in pieces))

    def test_important_conversation_must_be_covered(self):
        part = [(conv(1, 9), conv(1, 9)["text"]), (conv(2, 9, keep=False), "b")]
        with self.assertRaises(ValueError):
            chapters.check({"subjects": [{"text": "x", "ids": [2]}]}, part)
        self.assertEqual(len(chapters.check({"subjects": [{"text": "x", "ids": [1]}]}, part)), 1)

    def test_fragments_tasks_and_newest_first(self):
        blocks = chapters.build([conv(1, 9, tasks=["call"]), conv(2, 20), conv(3, 3, keep=False)], fake, tiny)
        self.assertEqual(blocks[0]["fragment_ids"], [3])
        self.assertEqual(blocks[1]["tasks"], ["fr call"])
        out = chapters.render("2026-11-28", blocks)
        self.assertLess(out.index("## Soir"), out.index("## Matin"))
        self.assertNotIn("## Nuit", out)

    def test_card_front_is_short_and_details_stay(self):
        block = chapters.build([conv(1, 9)], fake, tiny)[0]
        self.assertLessEqual(len(block["title"]), chapters.TITLE_CHARS)
        self.assertLessEqual(len(block["recap"]), chapters.RECAP_CHARS)
        self.assertEqual(block["subjects"], ["sujet 1"])
        self.assertTrue(chapters.shorten({"subjects": ["a b"], "title": "t"}, lambda *_: None)["recap"])

    def test_invented_dates_and_vague_titles_are_refused(self):
        subjects = ["Ajouter le rendez-vous du jeudi 3"]
        chapters.check_short("Rendez-vous jeudi 3", "agenda", subjects)
        for title, recap in (("Agenda", "rendez-vous 3 juin"), ("Agenda", "le 12"), ("Points clés", "agenda")):
            with self.assertRaises(ValueError):
                chapters.check_short(title, recap, subjects)

    def test_one_refused_part_keeps_the_day_and_late_tasks_change_signature(self):
        def broken(part, tasks):
            raise ValueError("refused")
        block = chapters.build([conv(1, 9)], broken, tiny)[0]
        self.assertEqual((block["conversation_ids"], len(block["subjects"])), ([1], 1))
        self.assertNotEqual(chapters.signature([conv(1, 9)]), chapters.signature([conv(1, 9, tasks=["x"])]))

    def test_nightly_redoes_only_missing_or_changed_past_days(self):
        db = chapters.database()
        cid = journal.add_conversation(db, [{"start_ms": at(9), "end_ms": at(9) + 1000, "text": "bonjour", "lang": "fr"}])
        journal.add_conversation(db, [{"start_ms": at(9, day=29), "end_ms": at(9, day=29) + 1000, "text": "today", "lang": "en"}])
        today = dt.date(2026, 11, 29)
        found = list(chapters.stale(db, today))
        self.assertEqual([d for d, _, _ in found], ["2026-11-28"])  # never the current day
        chapters.save(db, "2026-11-28", found[0][1], chapters.build(found[0][1], fake, tiny))
        self.assertEqual(list(chapters.stale(db, today)), [])
        with db:
            db.execute("INSERT INTO utterances(conversation_id,start_ms,end_ms,text) VALUES(?,?,?,'late')", (cid, at(9), at(9)))
        self.assertEqual(len(list(chapters.stale(db, today))), 1)

    def test_caller_may_only_be_named_as_company(self):
        subjects = ["Valider le devis de la toiture avec la banque"]
        chapters.check_short("Devis toiture", "avec Camille, devis", subjects, ["Camille"])
        chapters.check_short("Appel Camille et Sam", "devis toiture", subjects, ["Camille", "Sam"])
        for title, recap, callers, names in (("Camille valide le devis", "toiture", ["Camille"], ()),
                                             ("Devis toiture", "banque, selon Camille", ["Camille"], ()),
                                             ("Devis avec Nadia", "toiture", ["Camille"], ()),
                                             ("Nadia et devis", "toiture", [], ("Nadia",))):
            with self.assertRaises(ValueError):
                chapters.check_short(title, recap, subjects, callers, names)

    def test_front_gets_the_callers_of_each_subject(self):
        block = {"title": "t", "subjects": ["a", "b"], "people": ["Camille", "Sam"],
                 "elements": [{"links": [{"kind": "appel", "label": "pendant l'appel avec Camille et Sam"}]}, {"links": []}]}
        seen = []
        chapters.shorten(block, lambda s, calls, names: seen.append(calls))
        self.assertEqual(seen, [[["Camille", "Sam"], []]])


def element(text, hour, minute=0, links=()):
    return {"text": text, "time_ms": at(hour, minute), "links": list(links)}


def link(kind, source, minute, label=None):
    return {"kind": kind, "source": source, "time_ms": at(9, minute), "label": label or f"{kind} {source} {minute}", "detail": "d"}


def many(n=12):
    return {"period": "Matin", "start_ms": at(9), "subjects": [f"Sujet inventé {chr(65 + i)}" for i in range(n)],
            "elements": [element(f"Sujet inventé {chr(65 + i)}", 9, i) for i in range(n)]}


class Points(unittest.TestCase):
    def covered(self, block):
        points = block["points"]
        self.assertLessEqual(len(points), 5)
        indexes = [i for p in points for i in p["element_indexes"]]
        self.assertEqual(sorted(indexes), list(range(len(chapters.elements_of(block)))))
        for p in points:
            self.assertEqual(set(p), {"text", "time_ms", "element_indexes", "links"})
            self.assertTrue(0 < len(p["text"]) <= chapters.POINT_CHARS, p["text"])
            self.assertEqual(p["time_ms"], min(chapters.elements_of(block)[i]["time_ms"] for i in p["element_indexes"]))
            self.assertLessEqual(len(p["links"]), 3)
        self.assertEqual([p["time_ms"] for p in points], sorted(p["time_ms"] for p in points))

    def test_five_subjects_or_less_need_no_model(self):
        block = many(5)
        block["elements"][0]["text"] = "Une phrase inventée très longue " * 5

        def never(*_):
            raise AssertionError("no model")
        self.assertEqual(chapters.add_points(block, never), "code")
        self.covered(block)
        self.assertEqual(len(block["points"]), 5)
        self.assertTrue(block["points"][0]["text"].endswith("…"))
        empty = {"start_ms": at(9), "subjects": [], "elements": []}
        chapters.add_points(empty, never)
        self.assertEqual(empty["points"], [])

    def test_fallback_covers_everything_and_names_the_important_ones(self):
        block = many(19)
        important = {2: "Rendez-vous dentiste jeudi", 3: "Échéance du dossier vendredi", 11: "Décision : garder la salle bleue"}
        for i, text in important.items():
            block["elements"][i]["text"] = text

        def broken(*_):
            raise KeyError("x")
        for grouper in (broken, lambda *_: None):
            self.assertEqual(chapters.add_points(block, grouper), "secours")
            self.covered(block)
        shown = " | ".join(p["text"] for p in block["points"])
        for word in ("dentiste", "dossier", "salle"):
            self.assertIn(word, shown)
        self.assertIn("autre", shown)

    def test_two_long_important_subjects_share_one_line(self):
        elements = [element("Rendez-vous chez le notaire pour la maison inventée de la rue imaginaire", 9),
                    element("Date limite du formulaire de la bourse inventée à rendre au secrétariat", 10),
                    element("Autre chose", 11)]
        text = chapters.code_text(elements, [0, 1, 2])
        self.assertLessEqual(len(text), chapters.POINT_CHARS)
        self.assertTrue("notaire" in text or "Rendez-vous" in text)
        self.assertIn("Date limite", text)
        self.assertTrue(text.endswith("(+1 autre)"))

    def test_grouping_must_be_complete(self):
        elements = many(6)["elements"]
        callers = [[] for _ in elements]
        row = lambda numbers: {"text": "Sujet inventé", "subjects": numbers}
        for rows in ([row([1, 2, 3, 4, 5])], [row([1, 2, 3]), row([3, 4, 5, 6])], [row([1, 2, 3, 4, 5, 6, 7])],
                     [row([i]) for i in range(1, 7)], [row([True, 2, 3, 4, 5, 6])], [row([1, 2, 3, 4, 5, 6]), row([])], []):
            with self.assertRaises(ValueError):
                chapters.check_points({"points": rows}, elements, callers)
        found, reasons = chapters.check_points({"points": [row([1, 2, 3]), row([4, 5, 6])]}, elements, callers)
        self.assertEqual((found[1], reasons), (([3, 4, 5], "Sujet inventé"), []))

    def test_invented_or_vague_texts_are_refused(self):
        elements = [element("Rendez-vous dentiste jeudi 3", 9), element("Valider le devis de la toiture", 10),
                    element("Recette de soupe", 11), element("Horaires de la piscine le 12", 12)]
        callers = [[], ["Camille"], [], []]

        def verdict(text, numbers=(1, 2, 3), names=("Nadia",)):
            rows = [{"text": text, "subjects": list(numbers)}, {"text": "Horaires de la piscine le 12",
                    "subjects": [n for n in (1, 2, 3, 4) if n not in numbers]}]
            if len(numbers) != 3:
                self.fail("three subjects expected")
            return chapters.check_points({"points": rows}, elements, callers, names)[0][0][1]
        self.assertTrue(verdict("Dentiste jeudi 3 ; valider devis toiture ; soupe"))
        self.assertTrue(verdict("RDV dentiste, devis toiture avec Camille"))
        for text in ("Dentiste vendredi ; devis toiture", "Dentiste jeudi 4 ; devis toiture", "Dentiste ; devis juin toiture",
                     "Dentiste ; devis toiture le 12",                  # that number belongs to another line
                     "Dentiste ; devis toiture, voir Nadia", "Dentiste ; devis toiture avec Hector",
                     "Camille valide le devis ; dentiste", "Divers", "Organisation et soupe",
                     "Soupe et devis toiture",                          # the appointment is dropped
                     "**Dentiste** ; devis", "Dentiste devis https://x.invalid", "Dentiste devis " * 12, ""):
            self.assertIsNone(verdict(text), text)

    def test_model_retries_then_keeps_the_good_lines(self):
        block = many(8)
        sent = []

        def chat(messages, tokens):
            sent.append(messages)
            return {"points": [{"text": "Sujets inventés A à D", "subjects": [1, 2, 3, 4]},
                               {"text": "Réunion le 40 mars", "subjects": [5, 6, 7, 8]}]}
        with mock.patch.object(reconcile, "chat", chat), mock.patch.object(reconcile, "pause", lambda s: None):
            self.assertEqual(chapters.add_points(block), "modèle et code")
        self.covered(block)
        self.assertEqual(len(sent), 3)
        self.assertEqual(block["points"][0]["text"], "Sujets inventés A à D")
        self.assertNotIn("40", block["points"][1]["text"])
        for broken in (mock.patch.object(reconcile, "chat", side_effect=transcribe.Wait(3600, "limit")),
                       mock.patch.object(reconcile, "chat", side_effect=RuntimeError("Groq 500"))):
            with broken, mock.patch.object(reconcile, "DEADLINE", 1.0):
                self.assertEqual(chapters.add_points(block), "secours")
            self.covered(block)

    def test_everything_sent_is_masked_and_each_subject_is_sent(self):
        block = many(60)
        block["elements"][0]["text"] = "Numéro 0612345678 et bob@exemple.com " + "détail " * 80
        sent = []

        def http(url, body, content_type):
            sent.append(body.decode())
            raise RuntimeError("Groq 500")
        with mock.patch.object(transcribe, "http", http), mock.patch.object(reconcile, "pause", lambda s: None):
            chapters.add_points(block)
        self.covered(block)
        self.assertNotIn("612345678", sent[0] + json.dumps(block["points"]))
        self.assertNotIn("bob@", sent[0])
        self.assertIn("60. Sujet", sent[0])
        self.assertLess(len(sent[0]), 9000)

    def test_links_are_chosen_by_the_code(self):
        members = [element("a", 9, 0, [link("meme_moment", "claude_code", 1), link("meme_moment", "git", 5),
                                       link("concordant", "claude_code", 4)]),
                   element("b", 9, 1, [link("meme_moment", "mail", 2), link("appel", "calls", 3), link("appel", "calls", 3)])]
        self.assertEqual([(x["kind"], x["source"]) for x in chapters.point_links(members)],
                         [("appel", "calls"), ("concordant", "claude_code")])
        self.assertEqual(chapters.point_links([element("c", 9, 0, [link("meme_moment", "calendar", 1)])]), [])
        full = [element("d", 9, 0, [link("concordant", "mail", n) for n in range(5)] + [link("appel", "calls", 9)])]
        self.assertEqual([x["kind"] for x in chapters.point_links(full)], ["appel", "concordant", "concordant"])

    def test_saved_day_gets_points_and_keeps_its_signature(self):
        db = chapters.database()
        block = many(7)
        block.update({"title": "t", "recap": "r", "context": [link("meme_moment", "claude_code", 1), link("meme_moment", "git", 2),
                      *[link("meme_moment", "calendar", n) for n in range(3, 10)], link("appel", "calls", 10)]})
        block["elements"][0]["links"] = [link("meme_moment", "claude_code", 1), link("concordant", "claude_code", 2)]
        old = {"period": "Soir", "start_ms": at(20), "subjects": ["ancien sujet inventé"], "title": "t"}
        with db:
            db.execute("INSERT OR REPLACE INTO day_overview VALUES('2026-11-20','sig',?,1)", (json.dumps([block, old]),))
        out = io.StringIO()
        with mock.patch.object(chapters, "evidence_for", return_value=None), redirect_stdout(out), redirect_stderr(io.StringIO()):
            self.assertFalse(chapters.points_only(db, "2026-11-19"))
            self.assertTrue(chapters.points_only(db, "2026-11-20", dry=True, grouper=lambda *_: None))
            self.assertNotIn("points", db.execute("SELECT blocks FROM day_overview WHERE day='2026-11-20'").fetchone()[0])
            chapters.points_only(db, "2026-11-20", grouper=lambda *_: None)
        signature, stored, saved_at = db.execute("SELECT signature,blocks,at FROM day_overview WHERE day='2026-11-20'").fetchone()
        first, second = json.loads(stored)
        self.assertEqual((signature, saved_at, first["subjects"]), ("sig", 1, block["subjects"]))
        self.covered(first)
        self.covered(second)
        self.assertEqual([x["kind"] for x in first["elements"][0]["links"]], ["concordant"])
        self.assertEqual([x["source"] for x in first["context"]], ["calls"] + ["calendar"] * 4)
        self.assertNotIn("inventé", out.getvalue())  # numbers only

    def test_full_build_makes_points(self):
        def asker(part, tasks):
            return {"title": "T"}, [{"text": f"sujet inventé {n}", "ids": [1]} for n in range(9)]
        block = chapters.build([conv(1, 9)], asker, tiny, grouper=lambda *_: None)[0]
        self.covered(block)


if __name__ == "__main__":
    unittest.main()
