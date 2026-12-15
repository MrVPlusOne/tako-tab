#!/usr/bin/env python3
"""Read Cotabby's completion log: print recent completions for analysis, and turn recorded or saved
completions into benchmark corpora and an AI-judge sheet.

The app records each completion (exact prompt, inputs, token probabilities, what was shown, what
the user typed next) under ~/Library/Application Support/Tako Tab/CompletionLog: `recent/`
holds the last 100, `kept/` up to 1,000 older ones that know what the user typed next (thinned so
older months keep fewer), and `saved/` the ones marked in the Recent Completions window or with
ctrl-opt-B.

  last [N]        Markdown of the N most recent completions (default 3), for pasting to an AI.
  stats           Where time and suggestions go in recent and saved completions: latency, how often the prompt was rebuilt and
                  why (screen text changed, typed text edited, new field), and why shown
                  suggestions went away. Then, over every stored completion, how many suggestions
                  had a junk shape (`JUNK_SHAPES`: separator runs, shell prompts, Cotabby log lines,
                  code fences), which screen text can put in front of the model.
  show ID         Markdown of one completion (an id prefix is enough).
  corpus          phrase_eval corpora (one per language) whose reference is what the user typed
                  next, from kept and saved completions (or every completion with --all):
                      python3 scripts/completion_log.py corpus --out build/completions
                      python3 scripts/phrase_eval.py run --corpus build/completions/completions-en.json --model ...
  judge           A JSONL sheet and rubric for an AI judge: context, screen text, the suggestion
                  shown, suggestions from phrase_eval reports at the same points, and what the user
                  typed next.

  screen-input    The stored screen captures of completions (all saved ones, plus those behind a
                  corpus with --corpus), as input for ScreenTextReplayTests, which reruns OCR and
                  the screen-text pipeline on them with the current code. Pass the languages the
                  user writes in (Settings), or OCR reads only English and Chinese turns to garbage.
  rescreen        A copy of a corpus whose screen text comes from that replay, so phrase_eval can
                  compare screen-text changes on the same phrases:
      python3 scripts/completion_log.py screen-input --corpus build/completions/failures-en.json --out build/screens/input.json
      TEST_RUNNER_COTABBY_SCREEN_REPLAY=$PWD/build/screens/input.json TEST_RUNNER_COTABBY_SCREEN_REPLAY_OUT=$PWD/build/screens/new.json \
          TEST_RUNNER_COTABBY_SCREEN_REPLAY_LANGUAGES="English,Simplified Chinese" \
          xcodebuild test ... -only-testing:CotabbyTests/ScreenTextReplayTests
      python3 scripts/completion_log.py rescreen --corpus build/completions/failures-en.json --screen build/screens/new.json --out build/screens/failures-en.json

  history         Typing history for phrase_eval's --history: what the user had typed in each
                  completion, with its time, and for each phrase of a corpus the time of its
                  completion, so the replay gives a phrase only the writing before it:
      python3 scripts/completion_log.py history --corpus build/completions/completions-zh.json --out build/completions/history-zh.json
      python3 scripts/phrase_eval.py run --corpus build/completions/completions-zh.json --history build/completions/history-zh.json ...

  corpus --moments scores one word per completion: the word the user typed at its caret, with the
  field's text before it as context and the real text after the caret, from every completion (all
  folders). Words a Tab put in are left out (a completion's own Tab, or another one in the same
  field), since a replay of the model that suggested them would get them back for free.
  moments-manifest.json gives each phrase's time and the model the app ran then, so results can
  be split by the model the user was writing with:
      python3 scripts/completion_log.py corpus --moments --out build/moments

  corpus and judge with --failures keep only completions that went wrong against what the user
  typed next, a few per language and failure type, spread across apps (`failure_type`), and write
  failures-<lang>.json plus failures-manifest.json. phrase_eval's --screen-chars replays them with
  a smaller screen budget:
      python3 scripts/completion_log.py corpus --failures --out build/completions
      python3 scripts/phrase_eval.py run --corpus build/completions/failures-en.json --context screen --workers 1 --screen-chars 1000

Everything stays local; the files contain the user's own writing and screen text.
"""
import argparse
import collections
import json
import pathlib
import re

DEFAULT_LOG = pathlib.Path.home() / "Library/Application Support/Tako Tab/CompletionLog"
E2E_BUNDLE = "com.mrvplusone.cotabby.e2e"
CATEGORIES = ("conversation", "science", "entertainment", "work", "technology", "everyday", "travel")
HAN = re.compile(r"[㐀-鿿]")
WORD = re.compile(r"[^\W_]+(?:['’\-][^\W_]+)*", re.UNICODE)
RUBRIC = """# Judging autocomplete suggestions

Each row is one moment while the user was writing: the text before the caret (`context`), what
was on screen nearby (`screen`), what the user really typed next (`typed_next`), and one or more
suggestions. For each suggestion give a score and a few words of reason:

- 2: the user would accept it as is: it matches what they typed, or says the same thing naturally.
- 1: plausible and harmless, but not what they meant; they would ignore it.
- 0: wrong, odd or distracting (wrong facts, wrong language or tone, repeats, gibberish).

Judge the whole suggestion: a right first word followed by wrong words is at most 1. A shorter
correct suggestion beats a longer one that goes wrong. An empty suggestion scores 1 when nothing
useful could be predicted, else 0. Return JSON lines:
{"id": ..., "scores": {"<suggestion label>": {"score": 0|1|2, "reason": "..."}}}
"""


def load(log_dir, folders=("recent", "kept", "saved")):
    records = []
    for folder in folders:
        for path in sorted((pathlib.Path(log_dir) / folder).glob("*.json")):
            records.append(json.loads(path.read_text()))
    return sorted(records, key=lambda r: r["lastSeenAt"], reverse=True)


def markdown(record):
    trace = record["output"].get("trace") or {}
    tokens = " · ".join(f"`{t['text']}` {t['probability']:.0%}" for t in trace.get("tokens", []))
    rejected = trace.get("rejected")
    lines = [
        f"## Completion {record['id'][:8]}: {record['applicationName']}" + (f" · {record['windowTitle']}" if record.get("windowTitle") else ""),
        "",
        f"- Time: {record['createdAt']} (seen {record['seenCount']}x); model {record['settings'].get('model')}; "
        f"{record['output']['latencyMilliseconds']} ms; prompt {trace.get('promptTokens', 0)} tokens, {trace.get('reusedPromptTokens', 0)} reused"
        + (f" (reread: {trace['rebuildReason']})" if trace.get("rebuildReason") else ""),
        f"- Shown: {json.dumps(record['output'].get('shown'), ensure_ascii=False)}"
        + (f" (hidden: {record['output'].get('hiddenReason')})" if record["output"].get("shown") is None else ""),
        f"- Stop: {trace.get('stopReason', 'n/a')}, "
        f"length {record['inputs'].get('lengthPreset') or 'n/a'}",
        f"- Tokens: {tokens}" + (f" · stopped before `{rejected['text']}` {rejected['probability']:.0%}" if rejected else ""),
        f"- Accepted: {json.dumps(record['outcome'].get('acceptedText', ''), ensure_ascii=False)}; "
        f"typed next: {json.dumps(record['outcome'].get('typedNext'), ensure_ascii=False)}",
    ]
    if record["outcome"].get("hiddenBy"):
        lines.append(f"- Went away after {record['outcome'].get('visibleMilliseconds')} ms: {record['outcome']['hiddenBy']}")
    if record.get("comment"):
        lines.append(f"- Comment: {record['comment']}")
    lines += ["", "### Prompt", "", "````", record["prompt"], "````"]
    return "\n".join(lines)


def stats(records):
    """Summary of latency, prompt rebuilds and disappearing suggestions over the given records."""
    records = sorted(records, key=lambda r: r["createdAt"])
    if not records:
        return "No completions recorded."
    latency = sorted(r["output"]["latencyMilliseconds"] for r in records)
    pick = lambda q: latency[min(len(latency) - 1, int(len(latency) * q))]
    lines = [f"{len(records)} completions, {records[0]['createdAt']} to {records[-1]['createdAt']}",
             f"Latency ms: median {pick(.5)}, 75% {pick(.75)}, 90% {pick(.9)}, max {latency[-1]}"]
    causes, slow = collections.Counter(), collections.defaultdict(list)
    previous = {}
    for record in records:
        trace = record["output"].get("trace") or {}
        key = (record["applicationName"], record.get("windowTitle"))
        if trace.get("reusedPromptTokens", 0) < 0.5 * max(1, trace.get("promptTokens", 1)):
            before = previous.get(key)
            if trace.get("rebuildReason"):
                cause = re.sub(r"\d+", "N", trace["rebuildReason"])
            elif before is None:
                cause = "first request in this window"
            elif (before["inputs"].get("screenText") or "") != (record["inputs"].get("screenText") or ""):
                cause = "screen text changed" if record["inputs"].get("screenText") and before["inputs"].get("screenText") else "screen text appeared or dropped out"
            elif before["prompt"].split("\n")[0] != record["prompt"].split("\n")[0]:
                cause = "window or field description changed"
            else:
                cause = "typed text edited before the cached point"
            causes[cause] += 1
            slow[cause].append(record["output"]["latencyMilliseconds"])
        previous[key] = record
    rebuilt = sum(causes.values())
    lines.append(f"Prompt rebuilt from scratch: {rebuilt} of {len(records)} ({rebuilt / len(records):.0%})")
    for cause, count in causes.most_common():
        times = sorted(slow[cause])
        lines.append(f"  {count:3d}  {cause} (median {times[len(times) // 2]} ms)")
    shown = [r for r in records if r["output"].get("shown")]
    hidden = collections.Counter(r["output"].get("hiddenReason") for r in records if not r["output"].get("shown"))
    lines.append(f"Shown: {len(shown)}; nothing shown: {sum(hidden.values())}")
    for reason, count in hidden.most_common():
        lines.append(f"  {count:3d}  {reason}")
    gone = [r for r in shown if r["outcome"].get("hiddenBy")]
    lines.append(f"Shown and went away unaccepted: {len(gone)}")
    for reason, count in collections.Counter(r["outcome"]["hiddenBy"] for r in gone).most_common():
        quick = sum(1 for r in gone if r["outcome"]["hiddenBy"] == reason and (r["outcome"].get("visibleMilliseconds") or 0) < 500)
        lines.append(f"  {count:3d}  {reason} ({quick} within 0.5 s)")
    return "\n".join(lines)


# Shapes a suggestion should almost never have in prose, which raw screen text could teach the model:
# counted by `stats` so a filter on the suggestion is built only if they turn up.
JUNK_SHAPES = {
    "separator run": re.compile(r"([-=_*~#])\1{2,}"),
    "shell prompt": re.compile(r"(^|\n)\s*(\$|%|>>>|❯) "),
    "Cotabby log line": re.compile(r"\[Suggestion |BEGIN RAW|END RAW|\bstage=\w"),
    "code fence": re.compile(r"```"),
}


def junk_shape(text):
    """The first junk shape in `text`, or None."""
    return next((name for name, pattern in JUNK_SHAPES.items() if pattern.search(text or "")), None)


def junk_report(records):
    """How many suggestions (raw model output) had a junk shape, with a few examples each."""
    hits = collections.defaultdict(list)
    for record in sorted(records, key=lambda r: r["createdAt"], reverse=True):
        shape = junk_shape(record["output"].get("raw"))
        if shape:
            hits[shape].append(record)
    lines = [f"Suggestions with a junk shape: {sum(map(len, hits.values()))} of {len(records)} stored completions"]
    for shape, found in sorted(hits.items(), key=lambda item: -len(item[1])):
        shown = sum(1 for r in found if r["output"].get("shown"))
        lines.append(f"  {len(found):3d}  {shape} ({shown} shown)")
        for record in found[:3]:
            lines.append(f"         {record['id'][:8]} {record['applicationName']}: {record['output'].get('raw')!r}")
    return "\n".join(lines)


def language(record):
    typed = record["outcome"].get("typedNext") or ""
    return "zh" if HAN.search(typed) or HAN.search(record["inputs"]["typedText"][-40:]) else "en"


def reference(record, lang):
    """The user's next words: up to the first sentence end, at most 12 words (40 Han characters)."""
    typed = record["outcome"]["typedNext"]
    end = re.search(r"[.!?。！？\n]", typed)
    text = typed[: end.end()] if end else typed
    if lang == "zh":
        return text[:40]
    if not end and not text[-1:].isspace():
        # Recorded after five words, the last one possibly half typed ("actually u").
        text = text[: text.rstrip().rfind(" ") + 1] if " " in text.strip() else ""
    words = list(re.finditer(r"\S+", text))
    return text[: words[11].end()] if len(words) > 12 else text


FAILURE_TYPES = ("wrong-word", "went-too-far", "nothing-shown", "punctuation", "screen-miss")


def failure_type(record):
    """How a completion went wrong against what the user typed next, or None when what it showed
    was right (the start of what they typed).

    wrong-word: the first word shown was not the one typed. screen-miss: the same, but the typed
    word was in the screen text. went-too-far: the first word was right and later ones wrong (the
    stop came too late). nothing-shown: no suggestion although the user typed on. punctuation: the
    words were right but the punctuation or spacing after them was not."""
    typed = record["outcome"].get("typedNext") or ""
    shown = record["output"].get("shown") or ""
    if not shown.strip():
        return "nothing-shown"
    if typed.startswith(shown) or typed.lstrip().startswith(shown.lstrip()):
        return None
    letters = lambda text: re.sub(r"[\W_]+", "", text.lower())
    if letters(typed).startswith(letters(shown)):
        return "punctuation"
    lang = language(record)
    first = lambda text: (WORD.findall(text) or [""])[0].lower() if lang == "en" else re.sub(r"\s+", "", text)[:2]
    if first(shown) == first(typed):
        return "went-too-far"
    screen = (record["inputs"].get("screenText") or "").lower()
    target = first(typed)
    return "screen-miss" if len(target) >= (2 if lang == "zh" else 4) and target in screen else "wrong-word"


def phrase(record, index, phrase_id):
    """A phrase_eval phrase scoring the words the user typed next, or None when they are too few
    or the context already contains them."""
    lang = language(record)
    before = record["inputs"]["typedText"]
    # The phrase benchmark never scores a phrase's first word. The word before the one the user
    # was in leads the phrase, so the word being typed (most "Next word" misses) is scored too.
    words_start = before.rstrip()[: before.rstrip().rfind(" ") + 1].rstrip()
    split = words_start.rfind(" ") + 1 if lang == "en" else max(0, len(before.rstrip()) - 2)
    text = (before[split:] + reference(record, lang)).strip()
    prefix = before[:split]
    if len(WORD.findall(text)) < (1 if lang == "zh" else 2):
        return None
    if lang == "zh" and not HAN.search(reference(record, lang)):
        # Only punctuation followed ("。"): nothing for a word benchmark to score.
        return None
    title = record.get("windowTitle") or record["applicationName"]
    screen = marked_screen(record, record["inputs"].get("screenText") or "")
    if answer_in_context(text, screen + " " + prefix):
        return None
    return dict(
        id=phrase_id, category=CATEGORIES[index % len(CATEGORIES)], text=text,
        scenario=dict(kind="completion-log", applicationName=record["applicationName"],
                      bundleIdentifier=record["bundleIdentifier"], windowTitle=title, fieldPlaceholder="",
                      documentPrefix=prefix, screenText=screen.ljust(40, ".")))


MOMENT_CONTEXT_CHARACTERS = 300


def moment_phrase(record, index, tab_ranges):
    """A phrase_eval phrase scoring the one word the user typed at a completion's caret, or None when
    there is none to score: the caret is at the field's first word, punctuation came next, a Tab put
    in part of the word (`tab_ranges`, field offsets), or the context already holds it. The field's
    text before the word leads the phrase as context (`scoredWords` 1), and the text after the caret
    stays after it."""
    lang = language(record)
    before = record["inputs"]["typedText"]
    full = before + record["outcome"]["typedNext"]
    if lang == "zh":
        # Up to two Han characters past the caret; phrase_eval's own segmentation picks the word.
        run = re.match(r"[㐀-鿿]{1,2}", full[len(before):])
        if not run:
            return None
        start, end = len(before), len(before) + run.end()
        while start > 0 and HAN.match(full[start - 1]):
            start -= 1
    else:
        word = next((m for m in WORD.finditer(full) if m.end() > len(before)), None)
        # The word must be complete within what was typed next, with only spaces before it.
        if not word or word.end() >= len(full) or full[len(before):word.start()].strip():
            return None
        start, end = word.span()
    if any(a < end and start < b for a, b in tab_ranges):
        return None
    context_start = max(0, start - MOMENT_CONTEXT_CHARACTERS)
    lead = WORD.search(full, context_start)
    if not lead or lead.start() >= start:
        return None
    text = full[lead.start():end].strip()
    prefix = full[:lead.start()]
    suffix = record["inputs"]["textAfterCaret"]
    screen = marked_screen(record, record["inputs"].get("screenText") or "")
    if answer_in_context(text, " ".join((screen, prefix, suffix))):
        return None
    scenario = dict(kind="completion-log", applicationName=record["applicationName"],
                    bundleIdentifier=record["bundleIdentifier"], windowTitle=record.get("windowTitle") or record["applicationName"],
                    fieldPlaceholder="", documentPrefix=prefix, screenText=screen.ljust(40, "."))
    if suffix:
        scenario["documentSuffix"] = suffix
    return dict(id=f"moment-{record['id'][:8]}", category=CATEGORIES[index % len(CATEGORIES)], text=text,
                scenario=scenario, scoredWords=1)


def tab_ranges_by_record(records):
    """For each completion, the field offsets a Tab filled in from any completion of the same field:
    one in the same app whose typed text the field's text continues. A completion's Tab text starts
    where its taken characters end minus the text a Tab took; a few characters of slack cover a
    suggestion shown a little past its request's caret."""
    tabs = []
    for r in records:
        accepted = r["outcome"].get("acceptedText") or ""
        if accepted:
            caret = len(r["inputs"]["typedText"])
            taken = r["outcome"].get("takenCharacters") or len(accepted)
            tabs.append((r, max(caret, caret + taken - len(accepted)), caret + taken + 4))
    ranges = {}
    for r in records:
        full = r["inputs"]["typedText"] + (r["outcome"].get("typedNext") or "")
        ranges[r["id"]] = [(a, b) for other, a, b in tabs if other["bundleIdentifier"] == r["bundleIdentifier"]
                           and full.startswith(other["inputs"]["typedText"])]
    return ranges


def answer_in_context(text, context):
    """Whether every word of `text` appears in order in `context`, so a phrase would score
    nothing. Words are also split at hyphens and apostrophes, as phrase_eval's Swift check does
    when the context holds Chinese ("extra-long" on screen then contains "extra long")."""
    folds = (lambda value: " ".join(w.lower() for w in WORD.findall(value)),
             lambda value: " ".join(w.lower() for w in re.findall(r"[^\W_]+", value)))
    return any(fold(text) in fold(context) for fold in folds)


def marked_screen(record, screen):
    """A corpus screen text: a marker line keeps every screen distinct; it leads, so the line right
    above the field stays last."""
    title = record.get("windowTitle") or record["applicationName"]
    marker = f"[{title} · completion {record['id'][:8]}]"
    screen = screen.strip()
    return f"{marker}\n{screen[-(3990 - len(marker)):]}" if screen else marker


def failure_cases(records, per_type):
    """Up to `per_type` failed completions per language and failure type, newest first and taken
    from each app in turn, with one case per typed continuation (bursts repeat the same one)."""
    groups = collections.defaultdict(lambda: collections.defaultdict(list))
    seen = set()
    for record in sorted(records, key=lambda r: r["createdAt"], reverse=True):
        kind = failure_type(record)
        lang = language(record)
        key = (phrase(record, 0, "key") or {}).get("text", "").lower()
        if kind is None or key in seen:
            continue
        seen.add(key)
        groups[(lang, kind)][record["applicationName"]].append(record)
    cases = []
    for (lang, kind), by_app in sorted(groups.items()):
        queues = [list(items) for items in by_app.values()]
        picked = []
        while len(picked) < per_type and any(queues):
            for queue in queues:
                if queue and len(picked) < per_type:
                    picked.append(queue.pop(0))
        cases += [(kind, record) for record in picked]
    return cases


def evaluation_records(args):
    folders = ("recent", "kept", "saved") if args.all or args.failures or args.moments else ("kept", "saved")
    records = [r for r in load(args.log, folders)
               if r["outcome"].get("typedNext") and not is_test_app(r) and not r.get("pinyin")]
    if not args.failures:
        return [(None, r) for r in records]
    usable = [r for r in records if phrase(r, 0, "check") is not None]
    return failure_cases(usable, args.per_type)


def corpus(args):
    cases = evaluation_records(args)
    out = pathlib.Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    stem = "failures" if args.failures else "moments" if args.moments else "completions"
    tab_ranges = tab_ranges_by_record([record for _, record in cases]) if args.moments else {}
    phrases = collections.defaultdict(list)
    manifest = []
    seen = set()
    for index, (kind, record) in enumerate(cases):
        if args.moments:
            item = moment_phrase(record, index, tab_ranges[record["id"]])
        else:
            item = phrase(record, index, f"{kind}-{record['id'][:8]}" if kind else f"completion-{record['id'][:8]}")
        lang = language(record)
        # Completions a few keys apart often score the same continuation; phrase_eval needs each
        # text once.
        if item is None or (lang, item["text"].lower()) in seen:
            continue
        seen.add((lang, item["text"].lower()))
        phrases[lang].append(item)
        manifest.append(dict(id=item["id"], language=lang, failure=kind, app=record["applicationName"],
                             shown=record["output"].get("shown"), typedNext=record["outcome"]["typedNext"],
                             createdAt=record["createdAt"], model=record["settings"].get("model")))
    for lang, items in phrases.items():
        path = out / f"{stem}-{lang}.json"
        path.write_text(json.dumps(dict(version=2, language=lang, phrases=items,
            provenance="The user's own writing from Cotabby's local completion log."), ensure_ascii=False, indent=1))
        print(f"{path}: {len(items)} phrases")
    if args.failures or args.moments:
        (out / f"{stem}-manifest.json").write_text(json.dumps(manifest, ensure_ascii=False, indent=1))
        counts = collections.Counter((m["language"], m["failure"] if args.failures else m["model"]) for m in manifest)
        print("cases:", ", ".join(f"{lang} {kind} {n}" for (lang, kind), n in sorted(counts.items())))
        print("apps:", dict(collections.Counter(m["app"] for m in manifest)))


def is_test_app(record):
    """Completions in the end-to-end test's own window: scripted typing, not the user's writing."""
    return record["bundleIdentifier"] == E2E_BUNDLE


def history(args):
    entries = [dict(text=r["inputs"]["typedText"], bundleIdentifier=r["bundleIdentifier"], createdAt=r["createdAt"])
               for r in load(args.log) if not is_test_app(r) and r["inputs"]["typedText"].strip()]
    records = corpus_records(args.log, args.corpus)
    missing = sorted(phrase_id for phrase_id, record in records.items() if record is None)
    if missing:
        raise SystemExit(f"No completion found for phrases {missing[:5]}")
    cutoffs = {phrase_id: record["createdAt"] for phrase_id, record in records.items()}
    out = pathlib.Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(dict(entries=entries, cutoffs=cutoffs), ensure_ascii=False, indent=1))
    print(f"{out}: {len(entries)} entries, cutoffs for {len(cutoffs)} phrases")


def corpus_records(log, corpus_path):
    """The completion behind each phrase of a corpus built by `corpus`, by phrase id."""
    by_prefix = {record["id"][:8]: record for record in load(log)}
    phrases = json.loads(pathlib.Path(corpus_path).read_text())["phrases"]
    return {p["id"]: by_prefix.get(p["id"].rsplit("-", 1)[-1]) for p in phrases}


def screen_input(args):
    records = [r for r in load(args.log, ("saved",))]
    if args.corpus:
        records += [r for r in corpus_records(args.log, args.corpus).values() if r]
    captures, missing = {}, 0
    for record in records:
        geometry = record.get("screenGeometry")
        image = pathlib.Path(args.log) / "images" / (record.get("screenshotFile") or "")
        if not geometry or not record.get("screenshotFile") or not image.is_file():
            missing += 1
            continue
        field_text = record["inputs"]["typedText"] + " " + (record["inputs"].get("textAfterCaret") or "")
        captures[record["id"]] = dict(id=record["id"], image=str(image), fieldText=field_text, geometry=geometry)
    out = pathlib.Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(list(captures.values()), ensure_ascii=False, indent=1))
    print(f"{out}: {len(captures)} captures; {missing} completions without a stored capture")


def rescreen(args):
    corpus_path = pathlib.Path(args.corpus)
    corpus_data = json.loads(corpus_path.read_text())
    screens = json.loads(pathlib.Path(args.screen).read_text())
    records = corpus_records(args.log, corpus_path)
    replaced, leaked = 0, 0
    kept = []
    for item in corpus_data["phrases"]:
        record = records.get(item["id"])
        if record and record["id"] in screens:
            screen = marked_screen(record, screens[record["id"]]).ljust(40, ".")
            # The new reading can show what the user went on to type (their sent message on
            # screen); a phrase whose answer is in its context scores nothing, as in `phrase`.
            if answer_in_context(item["text"], screen + " " + item["scenario"]["documentPrefix"]):
                leaked += 1
                continue
            item["scenario"]["screenText"] = screen
            replaced += 1
        kept.append(item)
    corpus_data["phrases"] = kept
    out = pathlib.Path(args.out)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(json.dumps(corpus_data, ensure_ascii=False, indent=1))
    print(f"{out}: screen text replaced in {replaced} of {len(kept)} phrases; "
          f"{leaked} left out because the new screen text shows their answer")


def judge(args):
    cases = evaluation_records(args)
    records = [record for _, record in cases]
    kinds = {record["id"]: kind for kind, record in cases}
    extra = collections.defaultdict(dict)
    for report_path in args.report or []:
        label, _, path = report_path.partition("=")
        report = json.loads(pathlib.Path(path).read_text())
        for phrase in report["phrases"]:
            if phrase["observations"]:
                extra[phrase["phrase"]["id"]][label] = phrase["observations"][0].get("shown") or ""
    out = pathlib.Path(args.out)
    out.mkdir(parents=True, exist_ok=True)
    with (out / "judge.jsonl").open("w") as sheet:
        for record in records:
            kind = kinds.get(record["id"])
            row_id = f"{kind}-{record['id'][:8]}" if kind else f"completion-{record['id'][:8]}"
            suggestions = {"live": record["output"].get("shown") or ""}
            suggestions.update(extra.get(row_id, {}))
            sheet.write(json.dumps(dict(
                id=row_id, app=record["applicationName"], comment=record.get("comment", ""),
                context=record["inputs"]["typedText"][-600:], screen=(record["inputs"].get("screenText") or "")[:800],
                typed_next=reference(record, language(record)), suggestions=suggestions,
                model=record["settings"].get("model")), ensure_ascii=False) + "\n")
    (out / "judge-rubric.md").write_text(RUBRIC)
    print(f"{out / 'judge.jsonl'}: {len(records)} rows; rubric in {out / 'judge-rubric.md'}")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--log", default=str(DEFAULT_LOG))
    commands = parser.add_subparsers(dest="command", required=True)
    last = commands.add_parser("last")
    last.add_argument("count", nargs="?", type=int, default=3)
    commands.add_parser("stats")
    show = commands.add_parser("show")
    show.add_argument("id")
    for name in ("corpus", "judge"):
        command = commands.add_parser(name)
        command.add_argument("--out", default="build/completions")
        command.add_argument("--all", action="store_true", help="Also use recent completions, not only kept and saved ones")
        command.add_argument("--failures", action="store_true",
                             help="Only failed completions (all folders), a few per language and failure type")
        command.add_argument("--per-type", type=int, default=8, help="With --failures: cases per language and failure type")
        command.add_argument("--moments", action="store_true",
                             help="One scored word per completion (all folders): the word typed at its caret, Tab-filled words left out")
        if name == "judge":
            command.add_argument("--report", action="append", help="label=path/to/report.json from phrase_eval on the corpus")
    screens = commands.add_parser("screen-input")
    screens.add_argument("--corpus", help="Also the completions behind this corpus's phrases")
    screens.add_argument("--out", default="build/screens/input.json")
    rescreened = commands.add_parser("rescreen")
    rescreened.add_argument("--corpus", required=True)
    rescreened.add_argument("--screen", required=True, help="ScreenTextReplayTests output")
    rescreened.add_argument("--out", required=True)
    histories = commands.add_parser("history")
    histories.add_argument("--corpus", required=True)
    histories.add_argument("--out", required=True)
    args = parser.parse_args()
    if args.command == "last":
        print("\n\n".join(markdown(r) for r in load(args.log)[: args.count]))
    elif args.command == "stats":
        print(stats(load(args.log, ("recent", "saved"))))
        print(junk_report(load(args.log)))
    elif args.command == "show":
        matches = [r for r in load(args.log) if r["id"].startswith(args.id)]
        print(markdown(matches[0]) if matches else f"No completion with id {args.id}")
    else:
        {"corpus": corpus, "judge": judge, "screen-input": screen_input, "rescreen": rescreen,
         "history": history}[args.command](args)


if __name__ == "__main__":
    main()
