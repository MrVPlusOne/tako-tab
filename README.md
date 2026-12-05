<p align="center">
  <img height="150" alt="Tako Tab icon" src=".github/assets/readme/tako-tab-icon.png" />
</p>

<h1 align="center">Tako Tab</h1>

<p align="center"><em>Screen-aware, local-first AI autocomplete for macOS. A fork of <a href="https://github.com/FuJacob/cotabby">Cotabby</a>.</em></p>

<p align="center">
  <a href="LICENSE"><img alt="License: AGPL v3" src="https://img.shields.io/badge/license-AGPL--3.0-blue.svg" /></a>
  <img alt="Swift" src="https://img.shields.io/badge/Swift-F05138?logo=swift&amp;logoColor=white" />
  <img alt="Platform" src="https://img.shields.io/badge/platform-macOS%2014%2B-lightgrey" />
</p>

---

Tako Tab is a personal fork of [Cotabby](https://github.com/FuJacob/cotabby), the open-source macOS
autocomplete by [@FuJacob](https://github.com/FuJacob) and its maintainers. Cotabby does the hard
platform work: following the focused text field through Accessibility, drawing ghost text beside the
caret in almost any app, running models on the Mac, and inserting what you accept. Tako Tab keeps all
of that and reworks what the model sees, how a suggestion behaves while you type, and how its quality
is measured, aimed at writing in English and Chinese with a small local model.

It is named after Tako, the maintainer's cat, who peeks over the Tab key in its icon. It installs as
its own app (`com.mrvplusone.takotab`), next to an official Cotabby without sharing its settings or
permissions. For signed releases, Homebrew and the full feature tour, use
[Cotabby](https://cotabby.app).

## What this fork changes

**The screen is context.** Tako Tab reads the text around the field you are typing in from a screen
capture (Vision OCR, in Chinese and English) and puts it before what you typed, ordered so the lines
nearest the field come last and the field's own text is left out. Screen text is read in at typing
pauses and held steady while you type, so it never delays a suggestion or takes back one that is
shown. It reaches the model as it was read (Cotabby's sanitizer is removed), within a token budget.
Clipboard context is removed.

**A suggestion is a window you walk through.** The ghost shows a fixed number of tokens ahead of the
caret (8 by default). `Tab` takes one word, and typing the same letters works too. A shown word never
changes: as you accept, the model continues from its own last token to refill the window, with the
prompt frozen for that suggestion, so a refill can never disagree with what you saw. The first word
appears as soon as it is decoded, and the prompt cache survives typing, retyped words and cancelled
reads.

**Smaller rules that matter while writing:**

- A `Tab` never takes punctuation that ends a word; the punctuation leads the next piece, and the
  ghost underlines exactly what the next `Tab` takes.
- Chinese input methods work: a suggestion appears after the input method commits, words are counted
  by segmentation, and Chinese on screen is read.
- A seam guard hides a suggestion that would join a word mid-way or start with a typo, while words
  from the screen and the document count as known.
- Code editors with their own completion (VS Code, Cursor, Xcode, JetBrains IDEs and others) are off
  by default, and the menu bar can switch Tako Tab off for the current app.
- A redesigned menu bar menu: accepted-word stats, aligned controls, and a typed or stepped token
  count.
- Fresh installs default to Qwen3.5 2B Base: on real failure cases it was as accurate as the 4B and
  Gemma 4 models, with the fastest first word (26 ms median on an M4 Max).

**Quality is measured on real typing, locally.** With Debug recording on (off by default), Tako Tab
keeps a completion log on the Mac: each suggestion's exact prompt, screen capture, token timings and
the text you kept afterwards. The Recent Completions window colors every piece of a suggestion by
what happened to it (kept, taken then deleted, or never taken), and Settings shows the share of
Tabbed words you kept. Failed completions become an evaluation set that `scripts/phrase_eval.py`
replays against other models, prompts and screen budgets, and stored captures can be replayed
through the OCR pipeline.

**End-to-end tests of what you see.** A ghost test types coherent sentences, in process with the
real model or with real keystrokes against the installed app, and fails on missing or one-word
ghosts, shown words that change, and `Tab`s that insert anything other than what was shown.

**Removed:** the certainty cutoff, the clipboard reader, the screen-text sanitizer, and update checks
(Sparkle is compiled out; the fork has no releases).

## What it keeps from Cotabby

Tako Tab adds AI autocomplete to almost any text field on your Mac. As you type, a gray suggestion appears inline next to your cursor. Press `Tab` to accept it a word at a time, or keep typing to ignore it.

The default Apple Intelligence and Open Source engines run on your Mac. No account or telemetry is
required. An optional OpenAI-compatible engine can connect to a server you configure.

### Cotabby's demo

<p align="center">
  <a href="https://www.youtube.com/watch?v=p3TIgxQFQGE"><strong>Watch on YouTube →</strong></a>
</p>

<div align="center">

|  |  |
|:---:|:---:|
| <img src="gifs/slack.gif" alt="Cotabby emoji autocomplete demo" width="400" height="225" /> | <img src="gifs/imessage.gif" alt="Cotabby autocomplete demo" width="400" height="225" /> |
| <img src="gifs/autocorrect.gif" alt="Cotabby autocorrect demo" width="400" height="225" /> | <img src="gifs/macros.gif" alt="Cotabby inline macros demo" width="400" height="225" /> |

</div>

### Features

- **Ghost-text autocomplete** — AI suggestions inline in almost any macOS text field; `Tab` accepts a word at a time
- **Emoji autocomplete** — type `:rocket:` and accept it without leaving the field
- **Inline macros** — type `/` for quick math, unit and currency conversion, dates, and random values
- **One-key autocorrect** — fix a likely typo with a single keystroke
- **Prediction controls** — choose how many tokens a suggestion shows, whether to predict ahead, and whether to suggest within words
- **Optional screen context** — control visual context independently of the local prediction settings

## Privacy

Privacy is the whole point, so the default engines keep generation on your Mac:

- Apple Intelligence and Open Source generation run on-device.
- The optional OpenAI-compatible engine sends a bounded request only to the endpoint you configure;
  that endpoint can be loopback, on your local network, or a public HTTPS service.
- No analytics, no telemetry, no crash reporting.
- A normal install never writes what you type to disk. Two opt-in features do, locally: typing
  history (encrypted, used as writing samples) and Debug recording (the completion log, with
  prompts and screen captures, under `~/Library/Application Support/Tako Tab`).
- Apart from a configured endpoint, the network is used only for model downloads, not suggestion
  generation. Tako Tab has no update checks.

## Engines

Tako Tab generates suggestions in three ways. You choose which in Settings → Engine:

- **Apple Intelligence** — Apple's model, built into macOS 26 or later on supported Macs. Nothing to download.
- **Open Source** — a small AI model you download that runs entirely on your Mac. Works on any supported Mac (macOS 14+), with or without Apple Intelligence.
- **OpenAI-compatible** — a completion or chat endpoint you configure, including local Ollama,
  another LAN host, or a public HTTPS service. Endpoint credentials are stored in Keychain.

If your Mac supports Apple Intelligence, that's the easiest place to start. Otherwise, use the Open Source engine and pick one of the built-in models:

| Model          | Size    | Good for                          |
| -------------- | ------- | --------------------------------- |
| Qwen3.5 0.8B | ~0.8 GB | Older or low-memory Macs; fastest |
| Qwen3.5 2B | ~1.6 GB | Fast, good for most writing (default) |
| Qwen3.5 4B | ~3.1 GB | Best balance                      |
| Gemma 4 E4B  | ~5.0 GB | Best quality                      |

Download any of them straight from the menu bar.

<details>
<summary><strong>Advanced:</strong> model files, custom models, and how generation works</summary>

<br />

Under the hood, the Open Source engine runs local GGUF *base* models in-process through [llama.cpp](https://github.com/ggerganov/llama.cpp) (via [CotabbyInference](https://github.com/FuJacob/cotabbyinference)). Instead of prompting an instruction-tuned chat model, Tako Tab treats the model as a pure text continuer and conditions it on your name, writing style, language, and on-screen context.

| Model          | File                             | Size    | Source                                                                       |
| -------------- | -------------------------------- | ------- | ---------------------------------------------------------------------------- |
| Qwen3.5 0.8B | `Qwen3.5-0.8B-Base.i1-Q6_K.gguf` | ~0.8 GB | [Hugging Face](https://huggingface.co/mradermacher/Qwen3.5-0.8B-Base-i1-GGUF) |
| Qwen3.5 2B | `Qwen3.5-2B-Base.i1-Q6_K.gguf`   | ~1.6 GB | [Hugging Face](https://huggingface.co/mradermacher/Qwen3.5-2B-Base-i1-GGUF)   |
| Qwen3.5 4B | `Qwen3.5-4B-Base.i1-Q5_K_M.gguf` | ~3.1 GB | [Hugging Face](https://huggingface.co/mradermacher/Qwen3.5-4B-Base-i1-GGUF)   |
| Gemma 4 E4B  | `gemma-4-E4B.i1-Q4_K_M.gguf`     | ~5.0 GB | [Hugging Face](https://huggingface.co/mradermacher/gemma-4-E4B-i1-GGUF)       |

**Bring your own model.** Any GGUF small enough to run on-device works. Drop a `.gguf` file into the models folder and refresh the model list from the menu bar. Browse the [unsloth GGUF collection](https://huggingface.co/unsloth) for more variants — smaller quants (`Q3_K_M`, `Q4_K_S`) trade quality for size; larger models give better completions at the cost of memory and per-token latency.

For the full suggestion pipeline, see [ARCHITECTURE.md](ARCHITECTURE.md).

</details>

## Install

**Compatibility:** macOS 14.0 or later. The Apple Intelligence engine needs macOS 26 or later on a supported Mac; on older systems, use the Open Source engine.

Tako Tab has no releases; build it from source with Xcode and an Apple Development certificate (a
free Personal Team works):

```bash
git clone https://github.com/MrVPlusOne/cotabby.git tako-tab
cd tako-tab
scripts/dev-setup.sh          # writes your signing team to Config/Signing.local.xcconfig
COTABBY_SIGNING_IDENTITY="Apple Development: you@example.com (XXXXXXXXXX)" \
  scripts/build_and_run.sh verify Release
```

The script builds the **Tako Tab** scheme, signs it with your certificate so permissions survive
rebuilds, and installs it as `~/Library/Application Support/Tako Tab/Development/Tako Tab.app`. Every
checkout installs to that same path, because macOS asks again for screen-capture approval for each
new app location; run builds from there rather than copying the app elsewhere.

## Using Tako Tab

Start typing in almost any text field. When a gray suggestion appears:

- **`Tab`** — accept the next word. (Prefer whole phrases? Switch this in Settings → Acceptance Mode.)
- **`` ` `` (backtick)** — accept the entire suggestion at once.
- **`Esc`**, or just keep typing — dismiss it.

Every shortcut is rebindable under Settings → Shortcuts.

## Permissions

Tako Tab works inside other apps, so macOS asks for a few permissions. Each one maps to a specific feature, and Tako Tab walks you through them on first launch:

- **Accessibility** — read the text and cursor position in the field you're typing in, notice your typing so it knows when to suggest, detect the accept keys, and insert what you accept.
- **Screen Recording** *(optional, but it is what makes Tako Tab screen-aware)* — capture the window around your cursor for screen context, and to match the ghost text's font, size, and position to the app's own text where the app doesn't report them. Leave it off and everything else still works.

Tako Tab blocks generation, presentation, and insertion in password and other secure fields.

## Local Development

Requires Xcode and Command Line Tools. Apple Silicon is strongly recommended for local model performance. For setup, build, test, and contribution workflow details, start with [CONTRIBUTING.md](CONTRIBUTING.md).

```bash
git clone https://github.com/MrVPlusOne/cotabby.git tako-tab
cd tako-tab
scripts/prepare_cotabby_workspace.sh
open build/cotabby-dependencies/Cotabby.xcworkspace
```

Use the **Tako Tab** scheme for local work. The workspace pins every package, including
CotabbyInference, to the exact revisions CI and releases build; preparation is automatic there.

If you want to understand the runtime and suggestion pipeline before contributing, read [ARCHITECTURE.md](ARCHITECTURE.md).

## Contributing

Changes that are not specific to this fork belong upstream in [Cotabby](https://github.com/FuJacob/cotabby). See [CONTRIBUTING.md](CONTRIBUTING.md) for setup, build, and PR guidelines, and [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md) for community expectations. For a tour of the runtime and suggestion pipeline, read [ARCHITECTURE.md](ARCHITECTURE.md).

## Acknowledgments

- [llama.cpp](https://github.com/ggerganov/llama.cpp), [CotabbyInference](https://github.com/FuJacob/cotabbyinference), [Sparkle](https://github.com/sparkle-project/Sparkle), and [swift-log](https://github.com/apple/swift-log) for runtime, updates, and logging.
- [LaunchAtLogin](https://github.com/sindresorhus/LaunchAtLogin-Modern) for macOS login-item integration.
- Apple's FoundationModels, Accessibility, SwiftUI, and AppKit for on-device generation and macOS integration.
- [GitHub gemoji](https://github.com/github/gemoji) and Hugging Face for the emoji data and downloadable models.
- [SymSpell](https://github.com/wolfgarbe/SymSpell) by Wolf Garbe (MIT) for multilingual autocorrect; frequency dictionaries derive from [Google Ngrams](https://books.google.com/ngrams) (CC BY 3.0) and licensed SCOWL/Hunspell word lists.
- Everyone who filed issues, tested prereleases, and sent pull requests.

## Created by

Tako Tab is maintained by <a href="https://github.com/MrVPlusOne">@MrVPlusOne</a>.

Cotabby was originally created by <a href="https://github.com/FuJacob">@FuJacob</a>.

Cotabby's active maintainers:
- <a href="https://github.com/FuJacob">@FuJacob</a>
- <a href="https://github.com/akramj13">@akramj13</a>

Cotabby's previous maintainers:
- <a href="https://github.com/jam-cai">@jam-cai</a>


## License

Tako Tab, like Cotabby, is licensed under the [GNU Affero General Public License v3.0](LICENSE). You can use, study, modify, and redistribute the app, but if you distribute a modified version or make one available to users over a network, you must provide the corresponding source code under the same license.

Third-party dependencies, emoji data, and downloadable model weights keep their own licenses and usage terms. Bundled third-party notices (SymSpell and the autocorrect frequency dictionary) are reproduced in [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).
