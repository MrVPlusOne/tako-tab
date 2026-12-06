"""The completion-log reader must print records for analysis, build corpora phrase_eval accepts that
score exactly the words the user typed next, and write a judge sheet with the live suggestion."""
import importlib.util
import json
import pathlib
import subprocess
import sys
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]


def record(record_id, typed, typed_next, shown=" office", saved=True):
    return dict(
        id=record_id, dedupeKey=record_id, createdAt="2026-12-02T01:00:00Z", lastSeenAt="2026-12-02T01:00:00Z",
        seenCount=1, applicationName="Mail", bundleIdentifier="com.apple.mail", windowTitle="Re: offsite",
        prompt="Format: email\n\n" + typed,
        inputs=dict(typedText=typed, textAfterCaret="", screenText="Inbox · Re: offsite plans · Ana: shall we meet at the station?"),
        settings=dict(model="m.gguf", temperature=0.1, topK=20, topP=0.7, minP=0.08, repetitionPenalty=1, maxTokens=10),
        output=dict(raw=shown, shown=shown, latencyMilliseconds=80,
                    trace=dict(tokens=[dict(text=shown, probability=0.4)], stopReason="low_certainty", promptTokens=40,
                               reusedPromptTokens=30, certaintyFloor=0.2)),
        outcome=dict(acceptedText="", typedNext=typed_next), saved=saved, comment="wrong place", replays=[])


SCRIPT = ROOT / "scripts/completion_log.py"
SPEC = importlib.util.spec_from_file_location("completion_log", SCRIPT)
log_cli = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(log_cli)


class FailureTypeTests(unittest.TestCase):
    """Each failed completion is filed under what went wrong against what the user typed next."""
    def kind(self, shown, typed, typed_text="See you at the", screen=""):
        r = record("aaaa1111", typed_text, typed, shown=shown)
        r["inputs"]["screenText"] = screen
        r["output"]["shown"] = shown
        return log_cli.failure_type(r)

    def test_kinds(self):
        self.assertIsNone(self.kind(" station", " station tomorrow morning."))
        self.assertEqual(self.kind(None, " station tomorrow morning."), "nothing-shown")
        self.assertEqual(self.kind(" station.", " station tomorrow morning."), "punctuation")
        self.assertEqual(self.kind(" station at noon", " station tomorrow morning."), "went-too-far")
        self.assertEqual(self.kind(" office", " station tomorrow morning."), "wrong-word")
        self.assertEqual(self.kind(" office", " station tomorrow morning.", screen="Meet at the station"), "screen-miss")
        self.assertEqual(self.kind("下午", "上午十点在会议室见面吧。", typed_text="我们明天"), "wrong-word")


class JunkShapeTests(unittest.TestCase):
    """The shapes `stats` watches for; prose, hyphenated words and prices must not match."""
    def test_shapes(self):
        self.assertEqual(log_cli.junk_shape(" ------"), "separator run")
        self.assertEqual(log_cli.junk_shape("\n$ make test"), "shell prompt")
        self.assertEqual(log_cli.junk_shape("[Suggestion raw-output] stage=ready"), "Cotabby log line")
        self.assertEqual(log_cli.junk_shape(" ```swift"), "code fence")
        for prose in [" the two-phase plan", " costs $5 a month", " 50% done", " well -- maybe", " ok"]:
            self.assertIsNone(log_cli.junk_shape(prose), prose)


class CompletionLogTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        log = pathlib.Path(self.temp.name) / "log"
        (log / "saved").mkdir(parents=True)
        (log / "recent").mkdir()
        (log / "kept").mkdir()
        (log / "saved" / "a.json").write_text(json.dumps(record("aaaa1111", "See you at the", " station tomorrow morning. Then")))
        # Kept automatically (not saved): corpora use it like a saved record.
        (log / "kept" / "b.json").write_text(json.dumps(record("bbbb2222", "我们明天", "上午十点在会议室见面吧。", shown="下午", saved=False)))
        (log / "recent" / "c.json").write_text(json.dumps(record("cccc3333", "Thanks for", None, saved=False)))
        self.log = str(log)

    def tearDown(self):
        self.temp.cleanup()

    def run_script(self, *args):
        return subprocess.run([sys.executable, str(ROOT / "scripts/completion_log.py"), "--log", self.log, *args],
                              check=True, capture_output=True, text=True).stdout

    def test_last_prints_markdown_with_prompt_and_tokens(self):
        out = self.run_script("last", "1")
        self.assertIn("## Completion", out)
        self.assertIn("````", out)
        self.assertIn("40%", out)

    def test_stats_reports_latency_and_rebuilds(self):
        out = self.run_script("stats")
        self.assertIn("Latency ms: median", out)
        self.assertIn("Prompt rebuilt from scratch", out)
        self.assertIn("Suggestions with a junk shape: 0 of 3", out)

    def test_stats_counts_suggestions_with_junk_shapes(self):
        log = pathlib.Path(self.log)
        junk = record("dddd4444", "Done. Next", None, shown=" ----- END RAW PROMPT INPUT", saved=False)
        (log / "recent" / "d.json").write_text(json.dumps(junk))
        out = self.run_script("stats")
        self.assertIn("Suggestions with a junk shape: 1 of 4", out)
        self.assertIn("separator run (1 shown)", out)
        self.assertIn("dddd4444 Mail", out)


    def test_corpus_scores_the_typed_continuation_and_passes_phrase_eval_validation(self):
        self.run_script("corpus", "--out", self.temp.name)
        english = json.loads((pathlib.Path(self.temp.name) / "completions-en.json").read_text())
        # The word before the caret's word leads (unscored), so the word being typed is scored.
        self.assertEqual(english["phrases"][0]["text"], "at the station tomorrow morning.")
        self.assertEqual(english["phrases"][0]["scenario"]["documentPrefix"], "See you ")
        self.assertTrue((pathlib.Path(self.temp.name) / "completions-zh.json").exists())
        plan = subprocess.run([sys.executable, str(ROOT / "scripts/phrase_eval.py"), "plan", "--corpus",
                               str(pathlib.Path(self.temp.name) / "completions-en.json")], capture_output=True, text=True)
        self.assertEqual(plan.returncode, 0, plan.stderr)

    def test_failures_corpus_keeps_only_failed_completions_with_their_kind(self):
        # a and b showed " office" / "下午" where the user typed something else; c has no reference.
        # a's typed word ("station") was on screen, so it is a screen-context miss.
        self.run_script("corpus", "--failures", "--out", self.temp.name)
        manifest = json.loads((pathlib.Path(self.temp.name) / "failures-manifest.json").read_text())
        self.assertEqual(sorted((m["language"], m["failure"]) for m in manifest), [("en", "screen-miss"), ("zh", "wrong-word")])
        english = json.loads((pathlib.Path(self.temp.name) / "failures-en.json").read_text())
        self.assertEqual(english["phrases"][0]["id"], "screen-miss-aaaa1111")
        # The marker line leads, so the screen line nearest the field stays last.
        self.assertTrue(english["phrases"][0]["scenario"]["screenText"].startswith("[Re: offsite · completion aaaa1111]\n"))

    def test_screen_replay_input_and_rescreened_corpus(self):
        # Only completions with a stored capture and its geometry can be replayed.
        log = pathlib.Path(self.log)
        saved = json.loads((log / "saved" / "a.json").read_text())
        saved.update(screenshotFile="cap.heic", screenGeometry=dict(focusBounds=[[0.6, 0.2], [0.3, 0.02]]))
        (log / "saved" / "a.json").write_text(json.dumps(saved))
        (log / "images").mkdir()
        (log / "images" / "cap.heic").write_bytes(b"heic")
        self.run_script("corpus", "--failures", "--out", self.temp.name)
        corpus = pathlib.Path(self.temp.name) / "failures-en.json"
        replay_input = pathlib.Path(self.temp.name) / "input.json"
        self.run_script("screen-input", "--corpus", str(corpus), "--out", str(replay_input))
        captures = json.loads(replay_input.read_text())
        self.assertEqual([c["id"] for c in captures], ["aaaa1111"])
        self.assertEqual(captures[0]["fieldText"], "See you at the ")

        # The replayed screen text replaces the phrase's, behind the same marker line.
        screens = pathlib.Path(self.temp.name) / "screens.json"
        screens.write_text(json.dumps({"aaaa1111": "Ana: shall we meet at the station, or the office?"}))
        out = pathlib.Path(self.temp.name) / "rescreened.json"
        self.run_script("rescreen", "--corpus", str(corpus), "--screen", str(screens), "--out", str(out))
        phrase = json.loads(out.read_text())["phrases"][0]
        self.assertEqual(phrase["scenario"]["screenText"],
                         "[Re: offsite · completion aaaa1111]\nAna: shall we meet at the station, or the office?")
        self.assertEqual(phrase["text"], json.loads(corpus.read_text())["phrases"][0]["text"])

        # A new reading that shows the answer itself leaves the phrase out.
        screens.write_text(json.dumps({"aaaa1111": "Me: See you at the station tomorrow morning. Then lunch"}))
        self.run_script("rescreen", "--corpus", str(corpus), "--screen", str(screens), "--out", str(out))
        self.assertEqual(json.loads(out.read_text())["phrases"], [])

    def test_corpus_leaves_out_the_end_to_end_test_window(self):
        test_app = record("eeee5555", "Scripted text in the", " test window today", saved=False)
        test_app["bundleIdentifier"] = "com.mrvplusone.cotabby.e2e"
        (pathlib.Path(self.log) / "kept" / "e.json").write_text(json.dumps(test_app))
        self.run_script("corpus", "--out", self.temp.name)
        english = json.loads((pathlib.Path(self.temp.name) / "completions-en.json").read_text())
        self.assertEqual([p["id"] for p in english["phrases"]], ["completion-aaaa1111"])

    def test_corpus_scores_a_repeated_continuation_once(self):
        again = record("gggg7777", "See you at the", " station tomorrow morning. Then", saved=False)
        (pathlib.Path(self.log) / "kept" / "g.json").write_text(json.dumps(again))
        self.run_script("corpus", "--out", self.temp.name)
        english = json.loads((pathlib.Path(self.temp.name) / "completions-en.json").read_text())
        self.assertEqual(len(english["phrases"]), 1)

    def test_history_gives_each_phrase_the_time_of_its_completion(self):
        later = record("ffff6666", "收到，我们明天", "上午见。", saved=False)
        later["createdAt"] = "2026-12-03T01:00:00Z"
        (pathlib.Path(self.log) / "kept" / "f.json").write_text(json.dumps(later))
        self.run_script("corpus", "--out", self.temp.name)
        corpus = pathlib.Path(self.temp.name) / "completions-zh.json"
        out = pathlib.Path(self.temp.name) / "history.json"
        self.run_script("history", "--corpus", str(corpus), "--out", str(out))
        history = json.loads(out.read_text())
        self.assertEqual(history["cutoffs"], {"completion-bbbb2222": "2026-12-02T01:00:00Z",
                                              "completion-ffff6666": "2026-12-03T01:00:00Z"})
        self.assertIn(dict(text="收到，我们明天", bundleIdentifier="com.apple.mail", createdAt="2026-12-03T01:00:00Z"),
                      history["entries"])

    def test_judge_sheet_carries_the_live_suggestion_and_comment(self):
        self.run_script("judge", "--out", self.temp.name)
        rows = {json.loads(l)["id"]: json.loads(l) for l in (pathlib.Path(self.temp.name) / "judge.jsonl").read_text().splitlines()}
        self.assertEqual(len(rows), 2)
        self.assertEqual(rows["completion-aaaa1111"]["suggestions"]["live"], " office")
        self.assertEqual(rows["completion-aaaa1111"]["comment"], "wrong place")


if __name__ == "__main__":
    unittest.main()
