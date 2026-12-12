# Contributing To Cotabby

Thanks for helping improve Cotabby. This guide is the contributor entry point for local setup,
validation, and codebase orientation.

Cotabby is a macOS menu bar app that provides on-device inline autocomplete in other apps. The repo
is split by responsibility so contributors can make small, reviewable changes without spreading
platform-specific behavior across unrelated layers.

Please read and follow the [Code of Conduct](CODE_OF_CONDUCT.md) before participating.

## Before You Start

- Read [README.md](README.md) for the product overview and end-user setup.
- Read [ARCHITECTURE.md](ARCHITECTURE.md) before changing the suggestion pipeline, runtime
  lifecycle, or Accessibility behavior.
- Check for an existing issue or open one before starting substantial work.
- Prefer small, atomic PRs with a single clear objective. Large mixed-purpose changes are harder to
review, validate, and revert safely.
- Before implementing a change, make sure you can clearly explain:
   1. The problem being solved
   2. Why the current behavior is insufficient
   3. Why the proposed approach fits the existing architecture

## Development Prerequisites

You need:

- macOS 14.0 or later for running the app and tests.
- Xcode with Command Line Tools installed.
- An Apple ID added to Xcode (Settings > Accounts) if you want to launch the app from the IDE. A
  free account is enough; the paid Apple Developer Program is not required for local development.
  Contributors outside Cotabby's default development team run `scripts/dev-setup.sh` once to
  configure a local override (see Local Setup).
- SwiftLint for local lint checks. CI installs it with Homebrew when needed.
- XcodeGen if you need to change the project structure (targets, build settings, dependencies,
  or scheme). Install it with `brew install xcodegen`. CI installs it the same way.

Apple Silicon is strongly recommended for local model-runtime work.

## Local Setup

Clone the repo and open the project. If your Apple ID is not on Cotabby's development team, run the
one-time signing setup first:

```sh
git clone https://github.com/MrVPlusOne/tako-tab.git
cd tako-tab
scripts/dev-setup.sh
scripts/prepare_cotabby_workspace.sh
open build/cotabby-dependencies/Cotabby.xcworkspace
```

The committed `Config/Signing.xcconfig` defaults to Cotabby's development team, which lets team
members build immediately without Xcode modifying the generated project. `scripts/dev-setup.sh`
writes a gitignored `Config/Signing.local.xcconfig` with a contributor's own Apple Development team
id; that local value overrides the shared default and persists across pulls and project
regeneration. If you have not added an Apple ID to Xcode yet, do that first under Settings >
Accounts (a free account is enough), then re-run the script. To set the team by hand instead, copy
`Config/Signing.local.xcconfig.example` to `Config/Signing.local.xcconfig`, or pass it explicitly:
`DEVELOPMENT_TEAM=XXXXXXXXXX scripts/dev-setup.sh`.

You do not need a paid Apple Developer account to build or run Cotabby locally; a free personal
team can sign and launch it. The paid program is only needed to distribute notarized builds.

For everyday local work, use the **Tako Tab** scheme rather than `Cotabby`. It builds this fork's
app identity (`com.mrvplusone.takotab`, its own icon, auto-update disabled), so the permissions you
grant it never collide with a released copy of Cotabby you have installed, and your Accessibility
grant survives rebuilds. See [Run](#run).

## The Xcode Project Is Generated

`Cotabby.xcodeproj` is generated from `project.yml` by [XcodeGen](https://github.com/yonaskolb/XcodeGen).
It is committed to the repo, but **`project.yml` is the source of truth**.

Source files under `Cotabby/` and `CotabbyTests/` are auto-discovered by folder, so adding a new
file (including a new test) needs no project edit — just create it and regenerate. Only structural
changes (targets, build settings, package dependencies, scheme) require editing `project.yml`.

After any structural change, regenerate and commit the result:

```sh
xcodegen generate
```

CI runs the `XcodeGen` workflow on every PR and fails if the committed `Cotabby.xcodeproj` differs
from what `project.yml` produces. If that check is red, run `xcodegen generate` and commit the diff.
Avoid hand-editing the project in Xcode without mirroring the change into `project.yml`.

## How To Navigate The Repo

Start with these boundaries:

- `Cotabby/App/`: app lifecycle, composition root, and top-level coordinators
- `Cotabby/UI/`: SwiftUI presentation and menu/settings surfaces
- `Cotabby/Services/`: OS integrations, async work, permissions, and runtime boundaries
- `Cotabby/Models/`: shared value types, state snapshots, and protocol contracts
- `Cotabby/Support/`: pure rules, prompt helpers, normalization, and low-level utilities

Read [SOURCE_LAYOUT.md](SOURCE_LAYOUT.md) for the complete responsibility map. Swift folders do not
create namespaces, so nested folders exist for human navigation: keep a small cohesive subsystem
flat, and introduce a child folder only when at least two files form a stable, predictably named
responsibility. Put a direct unit test under the matching `CotabbyTests/` responsibility whenever
possible.

If you are changing behavior, prefer this order:

1. Pure logic in `Support/`
2. Side-effectful boundaries in `Services/`
3. Orchestration in `App/`
4. Presentation in `UI/`

That separation keeps behavior easier to test and reduces regressions in Accessibility-heavy code.

## Build

For a local compile check:

```sh
xcodebuild \
  -workspace build/cotabby-dependencies/Cotabby.xcworkspace \
  -scheme Cotabby \
  -configuration Debug \
  -destination 'platform=macOS' \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO \
  build
```

`CODE_SIGNING_ALLOWED=NO` keeps the build command usable on machines that do not have the project
owner's signing certificate. Use the shared team or your gitignored local override when you need to
launch the app locally.

## Run

From Xcode:

1. Select the **Tako Tab** scheme (see [Local Setup](#local-setup) for why).
2. Choose your Mac as the run destination.
3. Build and run. The app is named "Tako Tab" and has its own menu bar icon.
4. Complete onboarding.
5. Grant **Accessibility** to "Tako Tab" when prompted, and optionally
   **Screen Recording** for visual context. These map to the features in
   [README.md](README.md#permissions).
6. Pick a starting point; it downloads its Open Source model (Qwen3.5 2B for Everyday).

Because the dev build signs with your own stable team, macOS remembers these grants across
rebuilds. If a permission reads as enabled but the app behaves as if it is not (common after
switching signing identity, or when an earlier unsigned build left a stale entry), reset it and
grant again:

```sh
tccutil reset Accessibility com.jacobfu.tabby.dev
```

Then toggle the app back on in System Settings > Privacy & Security. Avoid ad-hoc "Sign to Run
Locally" builds for real testing: macOS ties the Accessibility grant to the code signature, so an
ad-hoc build changes identity on every rebuild and loses the grant each time.

If a suggestion does not appear or the overlay is misplaced, start with the focus and geometry
sections in [ARCHITECTURE.md](ARCHITECTURE.md) before changing coordinator logic.

## Test

Run the unit test suite:

```sh
xcodebuild test \
  -workspace build/cotabby-dependencies/Cotabby.xcworkspace \
  -scheme Cotabby \
  -destination 'platform=macOS' \
  -derivedDataPath build/DerivedData \
  CODE_SIGNING_ALLOWED=NO
```

CI retains upstream’s macOS 15 test runner and latest-stable Xcode selection. Run Python tooling tests with
`python3 -m unittest discover -s scripts/tests` and lint with `swiftlint --strict`. Clean
`build/DerivedData` after validation; do not run concurrent builds in the same checkout.

### Targeted tests while working, the full suite on CI

The full suite takes about 3 minutes on an Apple silicon Mac, and a few test classes take most of
it, so while iterating run only the classes your change touches. Build once, then rerun just those
classes:

```sh
xcodebuild build-for-testing \
  -workspace build/cotabby-dependencies/Cotabby.xcworkspace -scheme Cotabby \
  -destination 'platform=macOS' -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO
xcodebuild test-without-building \
  -workspace build/cotabby-dependencies/Cotabby.xcworkspace -scheme Cotabby \
  -destination 'platform=macOS' -derivedDataPath build/DerivedData CODE_SIGNING_ALLOWED=NO \
  -only-testing:CotabbyTests/SuggestionEngineRouterRoutingTests \
  -only-testing:CotabbyTests/SuggestionSessionReconciliationTests \
  -only-testing:CotabbyTests/SuggestionCoordinatorAcceptanceTests
```

Pick the test classes that mirror the files you changed (tests follow the production layout),
plus the classes of their direct callers when you change a shared interface.

For the full suite, push the branch to the fork instead of running it
locally: Tests, Lint and XcodeGen run there on every push (and on demand from the Actions
tab), and a change lands on `main` only after that branch's runs are green. A Tests run takes
5 to 8 minutes: about 3 to build and 2 to 3 to test, since CI runs the test classes in parallel,
plus any wait for a free runner when several branches push at once. Follow the runs with
`gh run list --repo MrVPlusOne/tako-tab --branch <branch>` and `gh run watch <run-id>`.

CI's runners cannot cover everything. A handful of tests skip there and run only on a developer
Mac: the live Accessibility tests (which also need the test host granted Accessibility), the
caret tests behind `TEST_RUNNER_COTABBY_LIVE_FOCUS_TESTS=1`, the host-font registry tests that look for installed apps, and every model-backed eval. Run those
locally when your change touches what they cover, along with the end-to-end ghost check and any
check that needs the installed app.

#### Pinyin keyboard checks

With WeChat Pinyin in Sogou Shuangpin mode and pinyin suggestions enabled, run the signed native
keyboard check with `GHOST_E2E_SCRIPTS=pinyin scripts/e2e/run_ghost_e2e.sh`. Set
`COTABBY_SIGNING_IDENTITY` to the identity used by the keyboard driver. It reads the visible
underline, checks two Tabs against the field and verifies that a host without a Paste menu can
still commit the input method’s own candidate with Space.

The same helper can drive a designated empty web editor. Open an owned scratch tab and launch
the helper in the background with `PINYIN_DRIVE_EMPTY_FIELD=1`, its `PINYIN_SCRATCH_URL` and
`PINYIN_SCRATCH_HINT`, the host bundle ID in `PINYIN_OBSERVATION_APP`, a window-title hint in
`PINYIN_OBSERVATION_WINDOW`, the autocomplete bundle ID in `GHOST_E2E_TARGET_ID` and an absolute
`PINYIN_OBSERVATION_REPORT` path. The report records whether the field matched the underlined
unit, the IME dialog closed, a fresh composition committed with Space, and the scratch was
cleared. WeChat can keep its pinyin input-source ID in English mode. The driver probes a
physical comma in the scratch field, erases it, and compares its translation across a standalone
Shift switch if needed. The driver restores the saved system input source through TIS even when the editor changes focus or
the scratch cleanup fails, then checks the final source. The first two spelling keys must produce a
visible native candidate window before the rest of the keys are posted. The report includes the
probe results and any language-switch restoration. Run `python3 scripts/e2e/require_unlocked_console.py` before opening the tab. A locked
Mac can have a large idle count while the login screen owns the keyboard.

For a physical-key check, launch the observer with the same host, window, target and report
variables plus the exact scratch URL, leaving `PINYIN_DRIVE_EMPTY_FIELD` unset. The observer
does not type, set focus, or switch input sources. For an installed Chromium web app, pass its
exact bundle ID in `PINYIN_OBSERVATION_WEB_APP`. The focused textarea must belong to that app
or its browser and match the scratch URL. With `PINYIN_READY_FILE` set, the observer writes
a readiness receipt once it verifies the scratch editor and required source; launching the
observer alone does not establish that the field is ready. With `PINYIN_CHECK_CAPTURE=1` it watches
whether the same card and candidate dialog stay visible during a physical region selection
and after returning to the editor. Set `PINYIN_VERIFY_MANUAL_CLEAR=1` to wait for the person
running the check to erase the scratch after the fresh composition.

Set `PINYIN_SCREENSHOT_ONLY=1` for the short physical region-capture check. Focus the designated
editor, bring up a pinyin card, take one screenshot and leave the editor focused. It checks the same
underlined card during the rectangle selection, while a screenshot thumbnail is visible, and when
the original editor regains focus. No Tab or new composition is needed.

For the reported latency of each pinyin keystroke, the opt-in
`PinyinRuntimeIntegrationTests/testReportPerKeystrokeLatency` takes a JSON case with
`prompt`, `keys`, `scheme` (`sogou` or `full`) and optional `maxTokens`. Set
`TEST_RUNNER_COTABBY_PINYIN_TIMING_CASE` and `TEST_RUNNER_COTABBY_PINYIN_TIMING_REPORT`
to absolute file paths and select the GGUF with `TEST_RUNNER_COTABBY_TEST_MODEL_PATH`. Run
in Release. The report separates first-key prefill from constrained decoding and reports
five timings and their median per prefix. Keep real editor prompts and reports local.

### Local Autocomplete Evaluations

The ordinary test suite checks deterministic request, cache, token-boundary, and scoring rules
without downloading a model. Two opt-in suites exercise an actual local GGUF:

- `LlamaSuggestionEvalTests` scores isolated writing contexts after normalization and display guards.
- `LlamaTypingSessionEvalTests` replays fixed editor snapshots for unfinished words, backspaces,
  rapid word-acceptance opportunities, paragraphs/lists, and edits before existing text. It compares
  cold versus prewarmed prompt caches, each with streaming disabled and enabled.

Both suites use sampler seed `42`, reported in the test output (and the typing report's JSON), so
baseline comparisons keep the same random sequence along with the same input text.

The typing suite records the time from scripted input to the first display-eligible candidate, the
first reference-matching word, and final output. It also records revisions, withdrawn suggestions,
late callbacks, cancellation drain time, and elapsed cancelled requests that produced no useful
word. That last value includes queueing and is **not** a measure of CPU/GPU time. Missing useful
output remains missing in the report rather than becoming a zero-millisecond success.

The replay uses production request construction, generation, normalization, and streaming guards,
with a fixed debounce. It does not measure Accessibility delivery, adaptive debounce, overlay
layout, or the coordinator's reuse of an accepted tail. A scripted Tab counts an acceptance
opportunity only when the displayed next-word chunk matches the intended insertion; the next
snapshot stays fixed regardless, so model comparisons receive the same text. These are not actual
user acceptance rates. The real app's debug-only `first-presentation` events separately report
`input_to_first_presentation_ms`: input to the controller accepting its first presentation state
update, including a reused tail. This excludes fade animation and screen compositor timing and
does not determine whether the text is useful.

Use Release builds for latency comparisons; Debug timings mostly measure unoptimized Swift work.
First compile the opt-in suites:

```sh
xcodebuild build-for-testing \
  -workspace build/cotabby-dependencies/Cotabby.xcworkspace \
  -scheme Cotabby \
  -configuration Release \
  -destination 'platform=macOS' \
  -derivedDataPath build/DerivedData \
  ENABLE_TESTABILITY=YES \
  SWIFT_ACTIVE_COMPILATION_CONDITIONS='$(inherited) RUN_LLAMA_EVAL' \
  CODE_SIGNING_ALLOWED=NO
```

By default the suites use the model available in Cotabby's normal runtime directory. To evaluate
a repo-local or other explicitly chosen model without changing app settings, set
`COTABBY_EVAL_MODEL_PATH` in the generated **test process environment**. Exporting a shell variable
before `xcodebuild` does not forward it into the app-hosted test runner. Find the generated run
file, then substitute its exact path and your model path below:

```sh
rg --files build/DerivedData/Build/Products | rg '\.xctestrun$'

# Replace the SDK/architecture filename with the one emitted by your build.
eval_run_path='build/DerivedData/Build/Products/Cotabby_macosx27.0-arm64.xctestrun'
eval_model_path='/absolute/path/to/model.gguf'
/usr/libexec/PlistBuddy \
  -c "Add :CotabbyTests:EnvironmentVariables:COTABBY_EVAL_MODEL_PATH string $eval_model_path" \
  "$eval_run_path"

xcodebuild test-without-building \
  -xctestrun "$eval_run_path" \
  -destination 'platform=macOS' \
  -derivedDataPath build/DerivedData \
  -only-testing:CotabbyTests/LlamaTypingSessionEvalTests
```

Use `Set` instead of `Add` when updating an existing override. The current scheme emits xctestrun
format 1, with `CotabbyTests.EnvironmentVariables`; if using a test plan that emits format 2,
set the same variable in that target's `EnvironmentVariables` under `TestConfigurations` and
`TestTargets`. Select `LlamaSuggestionEvalTests` instead to run the isolated-context suite. An
explicit invalid model fails the evaluation; an absent default model skips it with a hint.

JSON reports are written under the gitignored `build/eval/` directory. Preserve a baseline before
another run overwrites the same model's report, and compare the same model file, quantization,
build configuration, settings, and hardware. The synthetic reference continuations are not
exhaustive; inspect reported mismatches before treating a score change as a regression. The timing
instrumentation stores no prompts or typed text. Eval reports contain their synthetic fixtures and
generated suggestions; the existing `-cotabby-debug` LLM I/O log still records prompts/completions
as documented in [AGENTS.md](AGENTS.md). No new background writing-history collection is enabled.

### Changes to the native inference engine

Both app targets use the local Swift package in [Packages/CotabbyInference](Packages/CotabbyInference).
Change its C++ API, its tests and the app callers together. SwiftPM downloads the llama.cpp
XCFramework from the release URL in the package manifest and verifies its SHA-256 checksum.
When updating llama.cpp, change the URL and checksum together.

```sh
swift test --package-path Packages/CotabbyInference
```

The prepared Xcode workspace uses the app project and copies `Config/Package.resolved`
for the remote Swift dependencies. Run `scripts/prepare_cotabby_workspace.sh` before using
the workspace. `scripts/build_and_run.sh` and the release script run it automatically.

After validation, remove `build/DerivedData` when its build artifacts are no longer needed. Keep
any evaluation reports or model downloads you still need separately under `build/`.


## Lint

Run SwiftLint locally:

```sh
swiftlint --reporter github-actions-logging
```

The current CI lint gate is warnings-only. Treat warnings as cleanup work, but avoid bundling
unrelated style rewrites into functional PRs.

## Debugging

The shared Xcode scheme passes `-cotabby-debug` by default in Debug builds. This enables
developer-only diagnostics:

- **Focus debug overlay**: translucent panels showing caret geometry, element bounds, focus
  polling events, and visual-context pipeline status.
- **Suggestion debug logger**: color-coded console output for each generation cycle: prompt sent,
  raw model response, and normalized output.
- **Screenshot capture**: saves OCR debug screenshots to disk when the visual-context pipeline
  runs.

To disable it, uncheck `-cotabby-debug` in the scheme's Run → Arguments tab.

## Pull Requests

Before opening or updating a PR:

- Keep the change scoped to one problem.
- Explain what changed and why.
- Link the relevant issue with `Fixes #N` or `Refs #N`.
- Include screenshots or short recordings for visible UI changes.
- Run the relevant validation command for your change:
  - build for compile-only or docs-adjacent changes
  - tests for logic or pipeline behavior
  - SwiftLint for style-sensitive edits
- Call out skipped validation explicitly.
- Keep unrelated refactors out of the PR.
- Update docs when setup, release flow, permissions, architecture, or user-facing behavior changes.

Use the repository PR template and replace every placeholder section with concrete content grounded
in the actual diff and validation output.

## CI Expectations

PRs into `main` and pushes to `main` run the checks below; pushes to any other branch run all but
Build, whose compile the Tests run already covers:

- Build: `xcodebuild` compile check
- Tests: `xcodebuild test`
- Lint: SwiftLint warnings surfaced as GitHub annotations
- XcodeGen: the committed project matches `project.yml`

If CI fails because of your change, fix the root cause in the same PR. If the failure is unrelated
infrastructure noise, note that clearly in the PR description.
