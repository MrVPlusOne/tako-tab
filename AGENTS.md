# Cotabby Codex Instructions

## Project Identity

Cotabby is a macOS menu bar app for local-first inline autocomplete. The core loop is:

1. Track the currently focused editable field through Accessibility.
2. Monitor global keyboard input without stealing focus.
3. Decide whether the field, permissions, settings, and runtime are eligible.
4. Build an autocomplete request from the focused text context and optional visual context.
5. Generate through in-process llama.cpp or a configured OpenAI-compatible endpoint.
6. Normalize the model output into a short continuation.
7. Render ghost text near the caret.
8. Insert accepted chunks when the user presses `Tab` while keeping the remaining tail alive.

llama.cpp runs on the Mac. The endpoint backend may send the same bounded
request to loopback, LAN, or public HTTPS when the user explicitly selects it. Do not add or broaden
hosted transmission without explicit user scope and clear disclosure.

## Learning-First Collaboration

- Explain both the "what" and the "why" for architecture and code changes.
- Assume the user is actively learning Swift, AppKit, Accessibility APIs, llama.cpp integration,
  async/await, actor isolation, and macOS app architecture.
- Teach at the file, type, and subsystem level, not just the line level.
- Call out tradeoffs when there are multiple valid approaches.
- Prefer clean boundaries over quick coupling, especially across `App`, `UI`, `Services`, `Models`,
  and `Support`.

When creating or editing a file, explain:

- what the file is responsible for
- why the file exists as its own boundary
- which objects own it or collaborate with it
- how data flows into and out of it

When adding a `struct`, `class`, `enum`, actor, or protocol, explain:

- what responsibility it owns
- what other objects it collaborates with
- why it should exist as its own type instead of being folded into another file
- how long it lives and who owns it

## Repository Map

- `Cotabby/App/`: app entrypoint, composition root, lifecycle wiring, and coordinators.
- `Cotabby/UI/`: SwiftUI presentation grouped into menus, settings, onboarding, overlays, inline
  features, and reusable components.
- `Cotabby/Services/`: side effects and OS/runtime boundaries. AppKit panel controllers live under
  `Presentation`; other folders own focus, input, context, insertion, visual capture, inference,
  model management, permissions, power, spelling, and updates.
- `Cotabby/Models/`: shared values, settings snapshots, states, domain models, and contracts grouped
  by subsystem.
- `Cotabby/Support/`: deterministic policy, prompting, normalization, reconciliation, geometry,
  sanitization, logging, and low-level bridging helpers grouped by subsystem.
- `CotabbyTests/`: unit and microbench tests that mirror the production subsystem map. Prefer
  testing pure `Support/` and `Models/` logic when possible.
- `CotabbyInference`: the llama.cpp wrapper, consumed as a SwiftPM package
  (`github.com/FuJacob/cotabbyinference`) pinned to an exact upstream revision in `project.yml`.
  `scripts/prepare_cotabby_workspace.sh` checks out that same revision and must be bumped with it.
  Native API changes land upstream first; Cotabby carries no local patch.

Within a subsystem, child folders describe stable responsibilities rather than Swift namespaces.
Examples include `Services/Runtime/{Llama,OpenAICompatible}` and
`Support/Suggestion/{Request,Output,Acceptance,Session,Streaming}`. Keep a cohesive small subsystem
flat; add a child folder only when at least two files share a responsibility that a maintainer can
predict from its name. `SOURCE_LAYOUT.md` is the canonical placement map, and tests should mirror
the production responsibility wherever a direct correspondence exists.

## App Ownership

Start here when you need to understand lifecycle:

1. `Cotabby/App/Core/CotabbyApp.swift`
2. `Cotabby/App/Core/AppDelegate.swift`
3. `Cotabby/App/Core/CotabbyAppEnvironment.swift`

`CotabbyAppEnvironment` builds the long-lived dependency graph once. `AppDelegate` starts, stops,
and wires cross-subsystem subscriptions. SwiftUI views should observe objects from that graph
rather than creating services directly.

`SuggestionSettingsModel` publishes one value, `data` (`SuggestionSettingsData`), grouped into
general, engine, completion, context, correction, presentation, and shortcut domains. Readers use
the flat names (`settings.isFastModeEnabled`, forwarded to `data`), writes go through
`set(\.context.isFastModeEnabled, true)`, and observers use `publisher(for:)` or `snapshotPublisher`.
`SuggestionSettingsStore` keeps the existing flat UserDefaults keys stable in one table of
`SettingKey` rows (a new preference is one new row), and `SuggestionSettingsSnapshot` is the
immutable behavior boundary consumed by the suggestion pipeline.

This ownership rule prevents duplicate Accessibility observers, duplicate input monitors, runtime
reload races, and mismatched settings state.

## Suggestion Pipeline

Read the coordinator in this order:

1. `Cotabby/App/Coordinators/Suggestion/SuggestionCoordinator.swift`
2. `Cotabby/App/Coordinators/Suggestion/SuggestionCoordinator+Lifecycle.swift`
3. `Cotabby/App/Coordinators/Suggestion/SuggestionCoordinator+Input.swift`
4. `Cotabby/App/Coordinators/Suggestion/SuggestionCoordinator+Prediction.swift`
5. `Cotabby/App/Coordinators/Suggestion/SuggestionCoordinator+Acceptance.swift`

The coordinator owns orchestration plus active suggestion and presentation state. It should not
absorb every rule or state transition. Prefer:

- `SuggestionRequestFactory` for pure request construction
- `SuggestionAvailabilityEvaluator` for pure gating decisions
- `SuggestionUnits` for what a word is: the unit one Tab takes, the window adds and the underline
  marks, and which scripts are written without spaces
- `SuggestionSessionReconciler` for acceptance and active-tail reconciliation
- `SuggestionTextNormalizer` for backend-independent output cleanup
- `SuggestionWorkController` for generation task identity/cancellation
- `SuggestionPlacement` for whether a result still fits the live caret (by content, waiting for
  keys and inserts the host has not published yet, `TextInTransit`)
- `SuggestionInteractionState` for active suggestion session storage; its `install` is the one
  place shown text is kept from shrinking, and a session's `SuggestionTail` says where more of it
  comes from
- `SuggestionStreamingState` for latest-wins partial coalescing
- `PostExhaustionAcceptanceState` for the bounded rapid-accept window after a tail is exhausted

This split matters because autocomplete is a state machine. Pure rules are easier to test and reason
about than coordinator mutations.

## Focus And Accessibility

Focus and geometry live in:

- `FocusTracker`: observes focus/value/selection changes and publishes snapshots.
- `FocusSnapshotResolver`: reduces raw AX elements into Cotabby-supported focus snapshots.
- `AXTextGeometryResolver`: resolves caret and input geometry.
- `AXHelper`: low-level Accessibility/Core Foundation helper calls.
- `FocusModels`: pure focus values, identities, capabilities, stale-result signatures, and the
  lightweight `FocusPollingEvent` used by the developer overlay.

Accessibility data is eventually consistent and app-specific. Browser editors, Electron apps,
native AppKit fields, and secure fields expose different AX shapes. Preserve stale-result guards,
`focusChangeSequence`, and capability checks unless the change explicitly replaces them. Known
shapes worth keeping in mind: CodeMirror (Obsidian) exposes a wrapped paragraph as one static-text
run plus a single-space spacer run per line, and its value runs paragraphs together with no
separator, so a paragraph is found from where its run was anchored in the value, never from the
last line break (`WrappedRunAnchor` hands both that run and a single-line paragraph run to
`PixelCaretLocator`, which reads the caret from the run's pixels, a one-line run in its own line
box, and carries it forward by the typed advance while the ghost covers the run);
Chromium's address bar keeps its inline completion selected after the caret (stripped by the
resolver and held as the host's marked text, never treated as a user selection) and answers every
bounds query with a zero rect (the caret comes from its pixels, `PixelCaretLocator`); Mail's compose
header rows are `AXTextField`s with identifiers `Mail.toField`, `Mail.ccField`, `Mail.subjectField`
where Tab moves to the next field, so they are blocked (`MailHeaderFieldDetector`), and the body is
an `AXWebArea` described "message body". Chromium composers report `AXPlaceholderValue` only while
empty (the Claude desktop composer's "Type / for commands." disappears a poll or two after the first
character and comes back when the field is cleared), so `FocusedInputPollingSignature` treats a
disappearing placeholder as no evidence and only a different shown placeholder as navigation. A Chromium or Electron host reports its font size in CSS
pixels and nothing of its zoom (the Claude desktop composer reports 14 and paints 15.4 at 110%),
and a contenteditable answers no width query: the ghost's size there follows the advance measured
from the caret's own movement (`CaretAdvanceSampler`), and the faces an allowlisted, signature-checked
host bundles in its own `Contents/Resources` are registered for the pixel match (`HostBundledFontRegistry`).

## Visual Context And OCR

Visual context currently flows through:

- `VisualContextCoordinator`: field-scoped visual-context session lifecycle. A field in a window
  read within the last five minutes starts with that window's last excerpt (`WindowExcerpts`).
- `ScreenshotContextGenerator`: screenshot -> OCR -> `OCRTextHygiene` cleanup -> bounded excerpt.
- `WindowScreenshotService`: captures the relevant window or region.
- `ScreenTextExtractor`: Vision OCR extraction, carrying per-line recognition confidence.
- `OCRTextHygiene`: pure cleanup of raw OCR (drops low-confidence lines and chrome noise). There is
  no model summarization step; a base model conditions fine on cleaned raw context.
- `FocusedFieldScreenRegion`: the focused field's own frame inside the capture. OCR lines inside it
  are dropped (the field's text is already the caret prefix) and its pixels are left out of the OCR
  cache's pixel hash, so a refresh whose only change is the user's typing reuses the previous OCR
  and yields an identical excerpt instead of a "screen context changed" reset. When Accessibility
  may have cut the field's text to its window around the caret (a long document), or could not read
  the text after the caret, only the caret's line band is excluded.
- `VisualContextExcerptStability`: OCR reads an unchanged screen differently on every refresh
  (truncation flicker, spinner digits, split lines, timers). A refresh that differs only that much
  keeps the excerpt in use byte-identical; a new message or another conversation still replaces it.
- `VisualContextModels`: configuration, status, and excerpt values.

Do not put raw screenshots, unbounded OCR dumps, or noisy AX tree text directly into prompts.
Normalize, bound, and mark unavailable states explicitly. Screen Recording permission is separate
from Accessibility.

## Runtime And Prompting

Runtime generation is split by responsibility:

- `SuggestionEngineRouter`: selects Open Source or the configured OpenAI-compatible endpoint.
- `LlamaSuggestionEngine`: request-to-prompt, llama result handling, and cache reset handoff.
- `OpenAICompatibleSuggestionEngine`: completion/chat transport, SSE streaming, and Ollama preload
  behavior for the configured endpoint.
- `LlamaRuntimeManager`: UI-facing runtime state, model selection, warmup, and lifecycle control.
- `LlamaRuntimeCore`: explicitly serialized native boundary around mutable llama.cpp pointers,
  prompt tokenization, KV-cache reuse, built-in sampler delegation, cancellation, and shutdown.
- `BaseCompletionPromptRenderer`: prompt construction for the Open Source path. The llama models are
  now *base* (non-instruct) GGUFs, so this renders a pure text continuation: no instruction preamble,
  custom rules and context fold into a short conditioning preface (a base model conditions on
  description, it does not obey commands), sections are character-budgeted via `PromptSectionBudget`,
  and the caret prefix comes last. Apple Intelligence was removed on Dec 5, 2026: on the real
  failure set it got the next word right 10% of the time against 32% for Qwen3.5 2B.
- `FillInTheMiddlePrompt`: the fill-in-the-middle prompt, only for models trained for it
  (`RuntimeModelCatalog.isFillInTheMiddleTrained`: Granite 4 Micro, the default since Dec 9, 2026,
  and Qwen2.5 Coder 3B and 1.5B, the 1.5B being onboarding's cheaper Quick choice), on by default
  and switchable per model in Settings > Engine & Model.
  Qwen3.5 has the infill tokens without the training, and the prompt makes it worse, so it always
  gets the base prompt. The prompt string marks the model's infill tokens and the caret with Unicode
  noncharacters; `LlamaRuntimeCore` turns them into the loaded model's own token IDs
  (`FillInTheMiddleTokens`, read from the GGUF vocabulary) and heals the text before the caret.

`LlamaRuntimeCore` is not a Swift actor. Its locks and lifecycle condition keep native pointer,
cache/decode, and shutdown work serialized while heavy generation runs away from MainActor. The
manager should publish state; the core should own native correctness.

Cotabby owns one autocomplete sequence. CotabbyInference therefore exposes one live native sequence
backed by llama.cpp slot zero; a changing external sequence ID rejects stale handles after reset.
The Swift generation loop owns the maximum output-token budget.

## UI And Overlays

- `OverlayController` owns the ghost-text panel lifecycle and positioning. Ghost glyphs are laid
  out by `GhostTextLayout` in the font `GhostFontResolver` resolves, on the baseline
  `GhostBaselinePolicy` (or a `HostBaselineCalibrator` measurement) gives, wrapping onto the host's
  next lines at the measured pitch. A caret with text after it on its line gets the card under the
  caret instead (`CompletionRenderModePolicy`): a ghost painted over the host's own characters
  reads as overwriting them. Change those pure helpers and their tests rather than nudging offsets
  in the controller.
- `SuggestionOverlayPresenter` decides whether a suggestion should be shown or hidden.
- `ModelStatusIndicatorController` owns the optional model-status mark at the field edge (thinking / nothing to suggest).
- `FocusDebugOverlayController` is for developer visibility and should stay gated behind debug
  options, not normal user settings.
- Settings panes (under `Cotabby/UI/Settings/Panes/`) and onboarding views should remain
  presentation-focused. Push behavior into services, models, or support helpers.

## Swift And Concurrency Rules

- Use `@MainActor` for UI, AppKit, SwiftUI state, most Accessibility access, and published models.
- Use actors or explicit serialization for mutable native/runtime state.
- Do not block the main actor with OCR, screenshots, model loading, or generation.
- Make cancellation and stale-result checks explicit around async work. The user can keep typing,
  switch apps, focus another field, or accept a partial suggestion while work is still running.
- Prefer narrow protocols from `SuggestionSubsystemContracts.swift` when the coordinator only needs
  behavior, not a concrete service.
- Treat Core Foundation and AX bridging as unsafe boundaries. Add comments that explain ownership,
  casting, and failure handling.

## Teaching Comment Standard

- Add real teaching comments, not labels.
- Prefer file-level and type-level `///` comments that explain purpose, ownership, and design.
- Add targeted inline comments for tricky lifecycle behavior, concurrency, cancellation, AX timing,
  Core Foundation bridging, native pointer state, and macOS quirks.
- Comments should explain why the code is written this way, which invariant it protects, or which
  pitfall it avoids.
- Avoid useless comments that merely restate the code.
- If Swift syntax is likely to be unfamiliar, annotate it briefly the first time it appears in a new
  concept-heavy area. Examples: `@Published`, `@ObservedObject`, `@StateObject`, `@MainActor`,
  `Task`, async/await, actor isolation, closures, convenience initializers, `AXUIElement`,
  `CFTypeRef`, and `unsafeBitCast`.

## Change Strategy

Prefer this order when changing behavior:

1. Pure rules in `Support/`
2. Domain models and contracts in `Models/`
3. Service boundary behavior in `Services/`
4. Coordinator orchestration in `App/`
5. SwiftUI/AppKit presentation in `UI/`

This order reduces regression risk because deterministic code changes before stateful orchestration.
It also creates better tests.

## Debugging & Logs

Cotabby has a structured logging system built for AI-assisted debugging. During development the app
is launched with `-cotabby-debug`, which enables on-disk JSONL sinks in addition to the always-on
Console.app stream.

**Log file locations** (only populated when `-cotabby-debug` is set):

- `~/Library/Logs/Cotabby/cotabby.jsonl` — main event stream. One JSON object per line, with all
  metadata flattened as top-level fields so it can be filtered with `jq`.
- `~/Library/Logs/Cotabby/llm-io.jsonl` — full LLM prompts and completions, one record per
  generation. Shares `request_id` with the main log so a single suggestion can be joined across
  files.
- `~/Library/Logs/Cotabby/ax-dump.txt` — most recent Chrome AX tree snapshot. Overwritten on each
  Chrome focus change (debounced by focused-element identity).
- `~/Library/Logs/Cotabby/screenshots/<app>/` — the latest 20 screen captures per app, as PNG plus
  the OCR text they produced.
- Rotated previous logs: `*.jsonl.1` (one-step rotation when a file exceeds 10 MB).
- `~/Library/Logs/<app>/strips/` — every calibration strip the overlay captured, as PNG plus a JSON
  sidecar (caret column, size, line text), written only while
  `defaults write <bundle> cotabbyDumpCalibrationStrips -bool YES` is set at launch. Replay one
  through `TypefaceMatcher` offline to see why a face was or was not matched.

**Correlation IDs.** Every prediction gets a `request_id` like `req_a3f9k2lq`, stamped on every log
line touching that request (coordinator state transitions, router selection, engine generation, LLM
I/O capture). Pull a complete history of one suggestion:

```bash
jq 'select(.request_id == "req_a3f9k2lq")' ~/Library/Logs/Cotabby/cotabby.jsonl
jq 'select(.request_id == "req_a3f9k2lq")' ~/Library/Logs/Cotabby/llm-io.jsonl
```

**Useful `jq` recipes:**

```bash
# Recent errors across the app
jq 'select(.level == "error")' ~/Library/Logs/Cotabby/cotabby.jsonl

# Llama generations slower than 500 ms
jq 'select(.engine == "llama" and .latency_ms > 500)' ~/Library/Logs/Cotabby/llm-io.jsonl

# Coordinator state transitions
jq 'select(.category == "suggestion" and .stage != null)' ~/Library/Logs/Cotabby/cotabby.jsonl

# Runtime model load/decode events
jq 'select(.category == "runtime")' ~/Library/Logs/Cotabby/cotabby.jsonl
```

**Symptom → category map:**

- Ghost text didn't appear → `suggestion` + `focus`
- Wrong text inserted → look up the request in `llm-io.jsonl`, then walk `suggestion` for
  acceptance
- Model won't load / decode fails → `runtime` + `models`
- Permission dialog loop → `app` (permission state transitions)
- Chrome-specific weirdness → start with `~/Library/Logs/Cotabby/ax-dump.txt`, then `focus`
- Wrong backend chosen → `suggestion` router selection log (`engine`, `fallback_engine`)

**Console.app fallback** (when `-cotabby-debug` wasn't set):

```bash
log show --predicate 'subsystem == "com.cotabby.app"' --last 10m
log stream --predicate 'subsystem == "com.cotabby.app"' --level debug
```

**Rule of thumb.** When a user reports a bug, first `tail` / `jq` the relevant file with the
symptom → category map. Do not ask the user to re-explain symptoms before checking the logs.

## Builds And Validation

Build, run, and test with Xcode as documented in
[`CONTRIBUTING.md`](CONTRIBUTING.md). Prepare the pinned dependency workspace with
`scripts/prepare_cotabby_workspace.sh` first; it pins every package exactly, as CI and releases do.
A plain `-project Cotabby.xcodeproj` build also compiles, but resolves non-native packages from a
local, unpinned `Package.resolved`. Local launches use the developer's own signing
team configured through `scripts/dev-setup.sh` and the `Tako Tab` scheme (this fork's app, bundle
identifier `com.mrvplusone.takotab`, Sparkle compiled out); the `Cotabby` target keeps upstream's
bundle identity and is only the unit-test host and CI compile target. Shared CI uses unsigned
compile checks and app-hosted tests.

Use the narrowest meaningful validation first, then broaden if the change touches shared behavior.
Keep DerivedData in `build/DerivedData`, avoid concurrent builds in the same checkout, and clean
it after validation. Verify cleanup before reporting completion.
Never move DerivedData to `~/Library/Developer/Xcode/DerivedData/Cotabby-*`.

```bash
xcodebuild -workspace build/cotabby-dependencies/Cotabby.xcworkspace -scheme Cotabby \
  -destination 'platform=macOS' build -derivedDataPath build/DerivedData
xcodebuild -workspace build/cotabby-dependencies/Cotabby.xcworkspace -scheme Cotabby \
  -destination 'platform=macOS' build-for-testing -derivedDataPath build/DerivedData
```

Always pass `-derivedDataPath build/DerivedData` so the output lands in the repo-scoped `build/`
directory (already gitignored) instead of accumulating under
`~/Library/Developer/Xcode/DerivedData/Cotabby-*`, where every build leaves a fresh multi-GB module
cache and SwiftPM checkout that nothing trims. When a task is done and the artifacts are no longer
needed, `rm -rf build/DerivedData` before reporting completion.

Two model-backed eval suites measure suggestion quality and are local-only (they need a downloaded
GGUF and are gated behind the `RUN_LLAMA_EVAL` compile flag). `test_reportEvalSuite` scores ordinary
continuations; `test_reportRecallSuite` scores whether context the user did not type (earlier field
text, screen OCR) actually reaches the completion. Run either with:

```bash
xcodebuild test -project Cotabby.xcodeproj -scheme Cotabby -destination 'platform=macOS' \
  -only-testing:CotabbyTests/LlamaSuggestionEvalTests/test_reportRecallSuite \
  SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) RUN_LLAMA_EVAL' \
  CODE_SIGNING_ALLOWED=NO -configuration Release ENABLE_TESTABILITY=YES \
  -derivedDataPath build/DerivedData
```

Quote latency only from a Release build; Debug inflates per-token Swift work by an order of magnitude.
Any change to prompt content, context budgets, sampling, or the model should be justified with a
before/after on both suites over identical cases.

The installed app is a SEPARATE target and scheme, `Tako Tab` (product `Tako Tab.app`). Building the
`Cotabby` scheme leaves it stale, so build Tako Tab explicitly and confirm the binary timestamp moved
before testing against it:

```bash
xcodebuild -project Cotabby.xcodeproj -scheme "Tako Tab" -configuration Release \
  -destination 'platform=macOS' build -derivedDataPath build/DerivedData
```

Changes to what the ghost shows while typing (window length, streaming, refills, Tab, type-through)
pass the end-to-end check before anyone is asked to try them: `scripts/e2e/run_ghost_e2e.sh` types a
scenario into its own window with real keystrokes against the installed Tako Tab and its real
model, reads back every presented ghost (`GhostTrace`), and fails on missing or one-word ghosts,
words that change once shown, Tabs that insert something other than what was shown, and missing
refills. It takes the keyboard for about two minutes, so tell whoever uses the Mac first.

Changes to how a suggestion is shown, grown, refilled, streamed, speculated, restored or accepted
(the coordinator's suggestion extensions, `SuggestionInteractionState`, `ActiveSuggestionSession`,
`HostPublicationLag`, the reconciler, the window) also update and rerun the TLA+ model in
`scripts/model-check/` (see its README): it checks every interleaving of typing, Tab, partials,
refills and the host's late Accessibility publish, which is where most of this code's bugs were.
A new counterexample there is a regression test before it is a fix.

Ghost placement changes are verified against the pixels the user sees, not against log counts: type
a fragment at the end of a field, capture the ghost, accept it, capture the host's own rendering of the
same words, and compare the two, the ghost's dx/dy in points per line. A placement fix is done when
every host checked (TextEdit, a Chrome contenteditable, an Obsidian note with one wrapped paragraph and
with several) stays within about 0.2pt on every line; a change that helps one host and moves another
is a regression even when its own log counters improve.

Run targeted tests for changed pure logic when available. If validation fails, report the exact
failure and distinguish a successful build-for-testing step from actual test execution.

Run the full suite on CI, not on the Mac: push the branch to the fork, where
Tests, Lint and XcodeGen run on every branch push, and land only on green runs. Locally, run the
test classes your change touches (`CONTRIBUTING.md`, "Targeted tests while working"), plus the
Mac-only checks CI cannot run when the change touches them.

The suite runs on a Mac someone is using. Tests that need real AppKit fields read over
Accessibility (`FocusSnapshotResolverLiveTests`, `AXHelperTests`, `AXTextGeometryResolverTests`)
host them in `TestHostWindow`: ordered in, so Accessibility sees them, but transparent and
click-through, so nothing appears on screen. Any new test that needs a real window uses it too.
They also skip before opening anything unless the test host is trusted for Accessibility
(`TestHostWindow.requireTrustedHost`); a host built in DerivedData usually is not, so to run them on
purpose, when the focus or Accessibility code changes, grant that `Cotabby.app` Accessibility first.
The two caret-geometry tests that read the system-wide focused element bring the test host to the
front and take the keyboard, so they run only with `TEST_RUNNER_COTABBY_LIVE_FOCUS_TESTS=1`; ask
whoever uses the Mac first.

## Git And Worktree Safety

- The worktree may already contain user edits. Never revert unrelated changes.
- Before editing, inspect `git status -sb` and the relevant files.
- Keep commits scoped. Do not silently include unrelated dirty files.
- Avoid destructive commands such as `git reset --hard` or `git checkout --` unless the user
  explicitly asks for that operation.
