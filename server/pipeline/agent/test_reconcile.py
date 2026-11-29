"""Synthetic data only: invented people, numbers and texts."""
import datetime as dt, json, os, sys, tempfile, unittest
from pathlib import Path
from unittest import mock
sys.path.insert(0, str(Path(__file__).resolve().parents[3] / "life"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
os.environ["DATA"] = tempfile.mkdtemp()
os.environ["LIFE_DIR"] = os.environ["DATA"]  # nor the real Spotify journal
os.environ["LIFE_DB"] = os.path.join(os.environ["DATA"], "life.db")
try:
    import store
    SCHEMA = store.SCHEMA
except ImportError:  # on the server only the agent folder is present
    SCHEMA = """CREATE TABLE IF NOT EXISTS items(id INTEGER PRIMARY KEY, source TEXT NOT NULL, uid TEXT NOT NULL, kind TEXT NOT NULL,
      start_ms INTEGER, end_ms INTEGER, thread TEXT, person TEXT, handle TEXT, direction TEXT, title TEXT, text TEXT, extra TEXT,
      UNIQUE(source, uid));"""
import sqlite3
import chapters, journal, life, reconcile, transcribe

DAY = "2026-11-28"
FOLDER = Path(tempfile.mkdtemp())
MIN = 60_000


def at(hour, minute=0):
    return int(dt.datetime(2026, 11, 28, hour, minute, tzinfo=journal.PARIS).timestamp() * 1000)


def conv(i, start, minutes=5, text="bla " * 100):
    return {"id": i, "start_ms": start, "end_ms": start + minutes * MIN, "text": text, "keep": True, "tasks": [],
            "spans": [(start, start + minutes * MIN)]}


class Journal:
    def __init__(self, name):
        self.path = FOLDER / f"{name}.db"
        self.path.unlink(missing_ok=True)
        self.n = 0
        sqlite3.connect(self.path).executescript(SCHEMA)
        life.PATH = self.path

    def add(self, source, start, text="", title=None, end=None, thread=None, person=None, direction=None, handle=None,
            kind="x", extra=None, uid=None):
        self.n += 1
        with sqlite3.connect(self.path) as db:
            db.execute("INSERT INTO items(source,uid,kind,start_ms,end_ms,thread,person,handle,direction,title,text,extra) "
                       "VALUES(?,?,?,?,?,?,?,?,?,?,?,?)", (source, uid or f"u{self.n}", kind, start, end, thread, person, handle,
                                                           direction, title, text, json.dumps(extra) if extra else None))

    def call(self, start, seconds, person="Camille Exemple", source="calls"):
        self.add(source, start, end=start + seconds * 1000, person=person, direction="entrant")


SUBJECT = "Valider le devis de la toiture"


def one_subject(part, tasks):
    return {"title": "Devis", "subjects": [{"text": SUBJECT, "ids": [1]}]}, [{"text": SUBJECT, "ids": [1]}]


def front(subjects, calls=None, names=()):
    return "Devis toiture", "devis"


def yes(text):
    """A model that accepts everything it is offered, and some numbers that were never offered."""
    out, current = {}, None
    for line in text.splitlines():
        if line.startswith("S"):
            current = int(line[1:line.index(":")])
        else:
            out.setdefault(current, [998]).append(int(line.split()[0][1:]))
    return {"links": [{"s": s, "c": c} for s, c in out.items()] + [{"s": 77, "c": [1]}, "junk", {"s": True, "c": [1]}]}


def build(conversations=None, matcher=yes):
    evidence = reconcile.load(DAY)
    blocks = chapters.build(conversations or [conv(1, at(14))], one_subject, front, evidence, matcher)
    return blocks, evidence


def links(blocks, kind=None):
    return [x for e in blocks[0]["elements"] for x in e["links"] if kind in (None, x["kind"])]


class Calls(unittest.TestCase):
    def test_answered_call_over_the_speech_is_linked_by_time(self):
        j = Journal("calls")
        j.call(at(13, 58), 600)
        j.call(at(14, 2), 0, "Nadia Zéro")          # no duration: never
        j.call(at(14, 3), 29, "Nadia Courte")       # under 30 s: never
        j.call(at(16), 900, "Paul Ailleurs")         # outside the speech
        blocks, _ = build()
        self.assertEqual([x["label"] for x in links(blocks)], ["pendant l'appel avec Camille"])
        self.assertEqual(blocks[0]["people"], ["Camille"])
        self.assertIn("pas qui a dit", links(blocks)[0]["detail"])
        self.assertNotIn("Exemple", json.dumps(blocks))
        self.assertNotIn("Nadia", json.dumps(blocks))

    def test_call_between_two_pieces_of_speech_is_not_linked(self):
        j = Journal("gap")
        j.call(at(14, 2), 60)
        c = conv(1, at(14), 10)
        c["spans"] = [(at(14), at(14, 1)), (at(14, 8), at(14, 10))]
        blocks, _ = build([c])
        self.assertEqual(links(blocks), [])
        self.assertEqual([x["kind"] for x in blocks[0]["context"]], ["appel"])  # still happened during the block
        self.assertEqual(blocks[0]["people"], [])

    def test_same_call_in_both_histories_and_unknown_number(self):
        j = Journal("twins")
        j.call(at(14, 1), 300, "+33 6 12 34 56 78", "calls")
        j.call(at(14, 1) + 2000, 301, "Camille Exemple, Sam Test", "whatsapp_calls")
        blocks, _ = build()
        self.assertEqual([(x["source"], x["label"]) for x in links(blocks)], [("whatsapp_calls", "pendant l'appel avec Camille et Sam")])
        j = Journal("unknown")
        j.call(at(14, 1), 300, "+33612345678")
        blocks, _ = build()
        self.assertEqual(links(blocks)[0]["label"], "pendant un appel (contact non identifié)")
        self.assertNotIn("612345678", json.dumps(blocks))


class Content(unittest.TestCase):
    def journal(self, name):
        j = Journal(name)
        j.add("whatsapp", at(14, 3), "Le devis pour la toiture arrive ce soir", thread="Camille Exemple", person="Camille Exemple")
        j.add("whatsapp", at(14, 4), "On mange des pâtes ?", thread="Sam Test", person="Sam Test")
        j.add("mail", at(9), "Voici le devis de la toiture, à signer", title="Devis toiture", person="Alex Martin <alex@exemple.fr>",
              handle="alex@exemple.fr", thread="INBOX")
        return j

    def test_time_alone_is_not_proof(self):
        self.journal("content")
        blocks, _ = build()
        found = {(x["kind"], x["source"], x["label"]) for x in links(blocks)}
        self.assertIn(("concordant", "whatsapp", "WhatsApp avec Camille"), found)
        self.assertIn(("concordant", "mail", "Mail : Devis toiture"), found)  # found by keywords, hours earlier
        self.assertNotIn(("concordant", "whatsapp", "WhatsApp avec Sam"), found)

    def test_model_refusal_leaves_no_link_at_all(self):
        self.journal("refused")
        blocks, evidence = build(matcher=lambda text: {"links": []})
        self.assertEqual(links(blocks), [])  # the time alone never makes a link
        self.assertEqual(blocks[0]["context"], [])  # nor puts a message in the day
        self.assertFalse(evidence.partial)

    def test_hallucinated_ids_and_unrelated_items_are_refused(self):
        self.journal("hallucinated")
        offered = []

        def liar(text):
            offered.append(text)
            return {"links": [{"s": 1, "c": list(range(0, 50)) + ["1", 1.0, None]}, {"s": 2, "c": [1]}]}
        blocks, _ = build(matcher=liar)
        self.assertNotIn("pâtes", offered[0])  # without shared words it is never even a candidate
        self.assertEqual(sorted(x["source"] for x in links(blocks, "concordant")), ["mail", "whatsapp"])

    def test_guard(self):
        def item(source="whatsapp", title="", body="", noise=False):
            return reconcile.item(source, title + body, at(14), title=title, body=body) | {"noise": noise}
        words = reconcile.significant(SUBJECT)
        check = lambda i: reconcile.guard(words, i, reconcile.rarity([i]), 100)
        self.assertTrue(check(item(body="devis toiture ok")))
        self.assertIsNone(check(item(body="le devis est prêt")))                       # one word
        self.assertIsNone(check(item(body="devis devis devis")))                       # the same word again
        self.assertIsNone(check(item(body="devis " + "x " * 300 + "toiture")))         # too far apart
        self.assertIsNone(check(item(body="devis toiture", noise=True)))               # marketing needs more
        self.assertTrue(check(item("calendar", "Toiture : visite")))                   # a rare long word in an event title
        self.assertIsNone(check(item("calendar", "Devis")))                            # a short one is not enough
        common = [item(body=f"devis toiture {n}") for n in range(40)]
        self.assertIsNone(reconcile.guard(words, common[0], reconcile.rarity(common), 40))  # words seen everywhere
        self.assertEqual(reconcile.significant("Prendre un rendez-vous demain avec les autres"), {})

    def test_marketing_footer_far_down_is_still_seen(self):
        j = Journal("footer")
        j.add("mail", at(14, 1), "devis toiture " + "texte " * 2500 + "unsubscribe", title="Offre", thread="INBOX")
        self.assertTrue(reconcile.load(DAY).items[0]["noise"])

    def test_masking_in_links_and_in_everything_sent_to_groq(self):
        j = Journal("mask")
        j.add("imessage", at(14, 1), "Devis toiture : appelle le 06 12 34 56 78 ou +1 (415) 555-0100, écris à bob@exemple.com, "
              "voir https://user:pw@docs.exemple.com/d/SECRETPATH?x=1 et exemple.fr/privé/42", thread="+33611223344",
              person="+33611223344")
        sent = []

        def fake_http(url, body, content_type):
            data = json.loads(body)
            sent.append(" ".join(m["content"] for m in data["messages"]))
            reply = {"links": [{"s": 1, "c": [1]}]} if data["messages"][0]["content"].startswith("You check") else {
                "title": "Devis toiture", "recap": "devis", "subjects": [{"text": SUBJECT, "ids": [1]}]}
            return {"choices": [{"message": {"content": json.dumps(reply)}}]}
        talk = "devis toiture, mon numéro 0612345678, mail bob@exemple.com, https://exemple.com/chemin/secret " * 8
        with mock.patch.object(transcribe, "http", fake_http):
            blocks = chapters.build([conv(1, at(14), text=talk)], evidence=reconcile.load(DAY))
        self.assertEqual(len(sent), 3)  # subjects, links, card front
        everything = " ".join(sent) + json.dumps(blocks, ensure_ascii=False)
        for secret in ("12 34 56", "612345678", "611223344", "555-0100", "bob@", "SECRETPATH", "privé/42", "chemin/secret", "user:pw"):
            self.assertNotIn(secret, everything)
        self.assertIn("docs.exemple.com", everything)
        self.assertEqual([x["kind"] for x in links(blocks)], ["concordant"])
        self.assertEqual(reconcile.mask("le 2026-11-28 à 14:05, 10 000 euros"), "le 2026-11-28 à 14:05, 10 000 euros")

    def test_contract_and_bounds(self):
        j = self.journal("bounds")
        j.call(at(14, 1), 120)
        for n in range(40):
            j.add("whatsapp", at(14, n % 5), f"autre chose numéro {n} " + "très long " * 80, thread=f"Ami{'x' * n} Test",
                  person=f"Ami{'x' * n} Test", direction="sortant")
        for n in range(10):
            j.add("calendar", at(14, n % 5), f"Détail {n}\nParticipants : Jean Secretnom", title=f"Événement {n}", end=at(15))
            j.add("safari", at(14, n % 5), "https://youtube.com/watch?v=abc", title=f"Vidéo {n}", thread="youtube.com")
            j.add("mail", at(14, n % 5), "Promo ! Se désabonner", title=f"Soldes {n}", person="Shop <newsletter@shop.com>", thread="INBOX")
        j.add("mail", at(14, 2), "devis toiture", title="devis toiture", thread="Junk", uid="spam")
        j.add("git", at(14, 2), "fix\nFichiers : a/b.py", title="fix", thread="repo", person="moi")
        j.add("mac_usage", at(14), thread="com.apple.dt.Xcode", end=at(14, 4), kind="app_usage")
        blocks, _ = build()
        b = blocks[0]
        self.assertEqual([e["text"] for e in b["elements"]], b["subjects"])
        self.assertEqual(set(b["elements"][0]), {"text", "time_ms", "links"})
        self.assertEqual(b["elements"][0]["time_ms"], at(14))
        self.assertEqual(len(b["context"]), 5)  # of 1 call and 10 events: nothing else may enter
        self.assertTrue(all(x["kind"] == "appel" or x["source"] == "calendar" for x in b["context"]))
        self.assertFalse([x for x in links(blocks) if x["kind"] == "meme_moment"])
        for x in links(blocks) + b["context"]:
            self.assertEqual(set(x), {"kind", "source", "time_ms", "label", "detail"})
            self.assertIn(x["kind"], ("appel", "concordant", "meme_moment"))
            self.assertLessEqual(len(x["label"]), 80)
            self.assertLessEqual(len(x["detail"]), 300)
        text = json.dumps(blocks, ensure_ascii=False)
        self.assertNotIn("Secretnom", text)
        self.assertNotIn("b.py", text)
        self.assertNotIn("watch?v", text)
        keys = lambda xs: {(x["source"], x["time_ms"], x["label"]) for x in xs}
        self.assertFalse(keys(links(blocks)) & keys(b["context"]))


class DayScope(unittest.TestCase):
    def test_context_is_only_what_overlaps_the_block(self):
        j = Journal("scope")
        j.add("calendar", at(13), title="Atelier inventé", end=at(14, 2))
        j.add("calendar", at(14, 6), title="Après le bloc", end=at(15))
        j.call(at(14, 7), 120)
        for source in ("claude_code", "whatsapp", "git", "notes"):
            j.add(source, at(14, 2), "ranger les photos", title="/tmp/essai", thread="Sam Test", person="moi")
        blocks, _ = build()
        self.assertEqual([x["label"] for x in blocks[0]["context"]], ["Agenda : Atelier inventé"])
        self.assertEqual(links(blocks), [])

    def test_claude_code_may_still_agree(self):
        j = Journal("claude")
        j.add("claude_code", at(14, 2), "le devis et la toiture", title="/tmp/essai", thread="s1", person="moi")
        blocks, _ = build()
        self.assertEqual([(x["kind"], x["source"]) for x in links(blocks)], [("concordant", "claude_code")])
        self.assertEqual(blocks[0]["context"], [])


class Failures(unittest.TestCase):
    def test_no_journal(self):
        life.PATH = FOLDER / "nothing.db"
        blocks, evidence = build()
        self.assertIsNone(evidence)
        self.assertEqual((blocks[0]["elements"][0]["links"], blocks[0]["context"], blocks[0]["people"]), ([], [], []))
        broken = FOLDER / "broken.db"
        broken.write_text("not a database" * 100)
        life.PATH = broken
        self.assertIsNone(reconcile.load(DAY))

    def test_groq_failure_keeps_the_day_without_content_links(self):
        j = Journal("groq")
        j.add("whatsapp", at(14, 3), "Le devis de la toiture", thread="Camille Exemple", person="Camille Exemple")
        j.call(at(14, 1), 120)

        def down(text):
            raise transcribe.Wait(3600, "rate limit")
        blocks, evidence = build(matcher=down)
        self.assertEqual({x["kind"] for x in links(blocks)}, {"appel"})
        self.assertTrue(evidence.partial)
        self.assertTrue(chapters.signature([conv(1, at(14))], evidence).endswith("|partiel"))

    def test_a_bug_in_linking_does_not_lose_the_day(self):
        Journal("bug").call(at(14, 1), 120)
        with mock.patch.object(reconcile, "context", side_effect=KeyError("x")):
            blocks, evidence = build()
        self.assertEqual((blocks[0]["subjects"], links(blocks), blocks[0]["people"]), ([SUBJECT], [], []))
        self.assertTrue(evidence.partial)

    def test_no_wait_beyond_the_night_budget(self):
        with mock.patch.object(reconcile, "DEADLINE", 1.0):
            with self.assertRaises(transcribe.Wait):
                reconcile.pause(10)
            with mock.patch.object(transcribe, "http", side_effect=transcribe.Wait(3600, "limit")):
                self.assertIsNone(chapters.condense(["a"]))


class Signature(unittest.TestCase):
    def sig(self):
        return reconcile.signature([conv(1, at(14))], reconcile.load(DAY))

    def test_only_relevant_new_data_changes_it(self):
        j = Journal("signature")
        empty = self.sig()
        j.add("safari", at(14, 1), title="page", thread="exemple.com")
        j.add("mac_usage", at(14, 1), thread="app", end=at(14, 2), kind="app_usage")
        j.add("notes", at(14, 1), "note modifiée", title="n")
        j.add("whatsapp", at(8), "loin des paroles", thread="Sam Test", person="Sam Test")
        j.add("mail", at(14, 1), "unsubscribe", title="promo", thread="INBOX")
        j.call(at(14, 2), 10)
        self.assertEqual(self.sig(), empty)
        seen = {empty}
        for add in (lambda: j.add("whatsapp", at(14, 6), "arrivé plus tard", thread="Sam Test", person="Sam Test", uid="late"),
                    lambda: j.call(at(14, 1), 200),
                    lambda: j.add("calendar", at(18), title="Visite", uid="event")):
            add()
            seen.add(self.sig())
        self.assertEqual(len(seen), 4)
        stable = self.sig()
        with sqlite3.connect(j.path) as db:  # masking rules or mailbox moves rewrite old rows
            db.execute("UPDATE items SET text='réécrit' WHERE uid='late'")
        self.assertEqual(self.sig(), stable)

    def test_unreadable_journal_does_not_redo_a_day(self):
        Journal("keep").call(at(14, 1), 200)
        conversations = [conv(1, at(14))]
        stored = chapters.signature(conversations, reconcile.load(DAY))
        self.assertTrue(chapters.unchanged(stored, chapters.signature(conversations, None)))
        self.assertFalse(chapters.unchanged(chapters.signature(conversations, None), stored))  # it came back: redo
        self.assertFalse(chapters.unchanged(stored, chapters.signature([conv(2, at(14))], None)))

    def test_night_run_skips_unchanged_days_without_calling_groq(self):
        j = Journal("night")
        j.call(at(14, 1), 200)
        db = chapters.database()
        journal.add_conversation(db, [{"start_ms": at(14), "end_ms": at(14, 5), "text": "devis"}])
        today = dt.date(2026, 11, 29)
        (day, conversations, evidence), = list(chapters.stale(db, today))
        chapters.save(db, day, conversations, chapters.build(conversations, one_subject_any, front, evidence, yes), evidence)
        with mock.patch.object(transcribe, "http", side_effect=AssertionError("no request")):
            self.assertEqual(list(chapters.stale(db, today)), [])
            j.add("imessage", at(14, 2), "nouveau", thread="Sam Test", person="Sam Test")
            self.assertEqual(len(list(chapters.stale(db, today))), 1)


def one_subject_any(part, tasks):
    return {"title": "Devis"}, [{"text": SUBJECT, "ids": [part[0][0]["id"]]}]


if __name__ == "__main__":
    unittest.main()
