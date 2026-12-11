<p align="center">
  <img height="140" alt="Tako Tab icon" src=".github/assets/readme/tako-tab-icon.png" />
</p>

<h1 align="center">Tako Tab</h1>

<p align="center"><em>Screen-aware, local-first AI autocomplete for macOS.</em></p>

<p align="center">
  <a href="https://mrvplusone.github.io/tako-tab/"><strong>Landing page</strong></a>
  &nbsp;·&nbsp;
  <a href="https://github.com/MrVPlusOne/tako-tab/releases/latest/download/Tako-Tab.dmg"><strong>Download Tako-Tab.dmg</strong></a>
  &nbsp;·&nbsp;
  <a href="https://github.com/MrVPlusOne/tako-tab/releases">Releases</a>
  &nbsp;·&nbsp;
  <a href="#install">Install guide</a>
</p>

<p align="center">
  <a href="LICENSE"><img alt="License: AGPL v3" src="https://img.shields.io/badge/license-AGPL--3.0-blue.svg" /></a>
  <img alt="Swift" src="https://img.shields.io/badge/Swift-F05138?logo=swift&amp;logoColor=white" />
  <img alt="Platform" src="https://img.shields.io/badge/platform-macOS%2014%2B-lightgrey" />
</p>

---

Tako Tab brings inline ghost-text autocomplete to almost any text field on your Mac, powered by a small local model that reads what is on your screen. Press `Tab` to accept a word at a time, or just keep typing to steer it in a new direction.

It is a fork of [Cotabby](https://github.com/FuJacob/cotabby) (by [@FuJacob](https://github.com/FuJacob) and its maintainers) that reworks screen context, suggestion stability, typing feel, fill-in-the-middle, and local quality measurement, built for everyday writing in English and Chinese. Named after Tako, the maintainer's cat, who peeks over the Tab key in the icon.

## See It in Action

### Context-aware suggestions
Tako Tab reads the text around your cursor with on-device OCR, so replies pick up specific details, metrics, names, and terms straight from the screen without delaying or clearing a suggestion while you type.

<p align="center">
  <img src="gifs/context-awareness.gif" alt="Tako Tab reading an ML post-training chat thread and metrics card on screen to suggest a context-aware reply" width="720" /><br />
  <sub><em>Real screen capture · Tako Tab + Gemma 4 E4B (demo app window).</em></sub>
</p>

### Stable, steerable typing
Suggestions stream in word by word inside a steady window ahead of your cursor. Shown words never jump or rewrite underneath you: `Tab` takes the underlined word and seamlessly refills the tail. Want to change direction? Type a few words and the suggestion adapts immediately to match your prefix.

<p align="center">
  <img src="gifs/stable-steering.gif" alt="Tako Tab accepting words with Tab and adapting immediately when steered while drafting a NeurIPS rebuttal" width="720" /><br />
  <sub><em>Real screen capture · Tako Tab + Gemma 4 E4B (demo app window).</em></sub>
</p>

## What Tako Tab Improves Over Cotabby

Cotabby handles the hard macOS foundation: tracking focused fields, drawing inline ghost text across apps, and running models on-device. Tako Tab builds on that foundation with a focus on everyday writing feel:

- **Suggestions use what's on your screen** -- reads the text around your cursor in the background so replies pick up real details without ever stalling or clearing what you see.
- **Fills in the middle** -- with a model trained for fill-in-the-middle (the default Granite 4 Micro), a suggestion typed in the middle of your text reads what comes after the cursor too and fills only the gap, stopping where your sentence picks up again.
- **Words never jump under you; type to steer** -- suggestions stream in word by word, `Tab` advances cleanly without rewriting shown words, and typing something else adapts right away.
- **Clear word and punctuation boundaries** -- a thin underline shows exactly what the next `Tab` inserts: a word with the punctuation and space that end it, so you can keep typing straight on.
- **Built for English and Chinese, including input methods** -- handles IME composition smoothly (including committing English letters with `Return`), segments Chinese words properly, and reads both languages on screen.
- **Off in code editors by default** -- stays out of VS Code, Cursor, Xcode, JetBrains IDEs, Zed, and other editors with their own completion, with a one-click per-app switch and compact stateful icon in the menu bar.
- **See how much typing Tab saves** -- Settings -> Statistics shows keystrokes saved, per day, per app and per model, from local counters; opt-in Debug recording also logs which suggestions you kept vs. deleted afterward. Ghost text is sized accurately in Safari and Chrome (including zoomed pages).

> Also included from Cotabby: optional OpenAI-compatible endpoints. Tako Tab drops Cotabby's inline emoji picker, `/` macros and one-key autocorrect, along with several rarely used settings, to keep Settings short.
>
> Tako Tab installs as its own app (`com.mrvplusone.takotab`) next to an official Cotabby install without sharing settings or permissions. Looking for notarized releases and Homebrew? Use upstream [Cotabby](https://cotabby.app).

## Privacy & Engines

Everything runs locally by default: no account, no analytics, no telemetry, and no background update checks (Sparkle is compiled out).

| Engine | Runs on | Notes |
| --- | --- | --- |
| **Open Source** *(default)* | Your Mac (in-process `llama.cpp`) | Works on macOS 14+. **Granite 4 Micro** *(default, ~2.8 GB download, about 3.8 GB of memory in use)*, trained for fill-in-the-middle, so it also reads the text after the cursor; **Qwen2.5 Coder 1.5B** (~1.3 GB, about 1.9 GB in use), also trained for fill-in-the-middle, cheaper and faster for Macs with 8 GB of memory. Also includes **Qwen3.5 2B** (~1.6 GB), **Gemma 4 E4B** (~5.0 GB), **Qwen2.5 Coder 3B** (~2.5 GB), **Qwen3.5 4B** (~3.1 GB), **Qwen3.5 0.8B** (~0.8 GB), or any local `.gguf`. |
| **OpenAI-compatible** *(optional)* | Your configured endpoint | Connects to Ollama, a LAN host, or an HTTPS service you choose. Credentials are stored in Keychain. |

- **Password and secure fields** are always blocked from reading, generation, and insertion.
- **Nothing you type is written to disk** unless you opt into Typing History (encrypted locally) or Debug recording (local completion log under `~/Library/Application Support/Tako Tab`).
- **Permissions:** **Accessibility** (required) reads the focused field and inserts accepted text. **Screen Recording** (optional, recommended) enables screen-aware context and pixel-accurate ghost placement; captures are read in memory and discarded unless Debug recording is on.

<details>
<summary><strong>Built-in model files & custom GGUFs</strong></summary>

<br />

The Open Source engine runs local GGUF *base* models via [llama.cpp](https://github.com/ggerganov/llama.cpp) and the [in-tree CotabbyInference package](Packages/CotabbyInference) as pure text continuers conditioned on your screen context and writing style.

| Model | File | Download | Memory in use | Notes | Source |
| --- | --- | --- | --- | --- | --- |
| **Granite 4 Micro** *(default)* | `granite-4.0-micro-base-Q6_K.gguf` | ~2.8 GB | ~3.8 GB | The best suggestions so far, weaker in Chinese; trained for fill-in-the-middle | [Hugging Face](https://huggingface.co/ibm-granite/granite-4.0-micro-base-GGUF) |
| Qwen3.5 2B | `Qwen3.5-2B-Base.i1-Q6_K.gguf` | ~1.6 GB | ~2.1 GB | Quick download, runs well on any Apple silicon Mac | [Hugging Face](https://huggingface.co/mradermacher/Qwen3.5-2B-Base-i1-GGUF) |
| Qwen2.5 Coder 1.5B | `Qwen2.5-Coder-1.5B.i1-Q6_K.gguf` | ~1.3 GB | ~1.9 GB | Cheaper and faster than Granite, for Macs with less memory; trained for fill-in-the-middle | [Hugging Face](https://huggingface.co/mradermacher/Qwen2.5-Coder-1.5B-i1-GGUF) |
| Gemma 4 E4B | `gemma-4-E4B.i1-Q4_K_M.gguf` | ~5.0 GB | ~6.1 GB | Larger, for Macs with 16 GB of memory or more | [Hugging Face](https://huggingface.co/mradermacher/gemma-4-E4B-i1-GGUF) |
| Qwen3.5 4B | `Qwen3.5-4B-Base.i1-Q5_K_M.gguf` | ~3.1 GB | ~3.8 GB | Mid-size alternative | [Hugging Face](https://huggingface.co/mradermacher/Qwen3.5-4B-Base-i1-GGUF) |
| Qwen3.5 0.8B | `Qwen3.5-0.8B-Base.i1-Q6_K.gguf` | ~0.8 GB | ~1.2 GB | Older or low-memory Macs | [Hugging Face](https://huggingface.co/mradermacher/Qwen3.5-0.8B-Base-i1-GGUF) |
| Qwen2.5 Coder 3B | `Qwen2.5-Coder-3B.i1-Q6_K.gguf` | ~2.5 GB | ~3.2 GB | Faster than Granite, weaker in Chinese; trained for fill-in-the-middle | [Hugging Face](https://huggingface.co/mradermacher/Qwen2.5-Coder-3B-i1-GGUF) |

Memory in use is what Tako Tab takes with the model loaded, measured on an Apple silicon Mac. Activity Monitor shows less, because llama.cpp maps the model file instead of copying it into the app, and the mapped file isn't counted in the app's figure.

Models trained for fill-in-the-middle get a prompt with a gap at the cursor, so the text after the cursor is part of it (Settings -> Engine & Model, on by default for each such model). The others always use the normal prompt.

Drop any `.gguf` into the models folder (available from the menu bar Model menu) and rescan to use your own model.

</details>

## Shortcuts

- **`Tab`** -- accept the next underlined word.
- **`Esc`** or keep typing -- dismiss or steer the suggestion.

Every shortcut is rebindable in Settings -> Shortcuts.

---

## Install

**Download:** [Tako-Tab.dmg](https://github.com/MrVPlusOne/tako-tab/releases/latest/download/Tako-Tab.dmg) (macOS 14 or later; built for Apple silicon and Intel, tested on Apple silicon).

1. Open `Tako-Tab.dmg` and drag **Tako Tab** into **Applications**.
2. Because Tako Tab isn't notarized by Apple (which requires a paid developer account), macOS blocks the first open: click **Done**, then open **System Settings -> Privacy & Security -> Open Anyway**.
3. Follow the onboarding prompts to grant **Accessibility** (required) and **Screen Recording** (recommended for screen-aware context), then pick a model: **Granite 4 Micro** (Everyday, the default) is a 2.8 GB download and uses about 3.8 GB of memory, and **Qwen2.5 Coder 1.5B** (Quick) is a 1.3 GB download using about 1.9 GB, cheaper and faster, and recommended on Macs with 8 GB of memory. The menu bar icon shows a down arrow until the model has downloaded.

The [latest release notes](https://github.com/MrVPlusOne/tako-tab/releases/latest) walk through first launch and permissions in detail.

<details>
<summary><strong>How it works under the hood</strong></summary>

<br />

- **Chinese input:** Under Settings → Suggestions → Chinese Input, select Full pinyin or Sogou Shuangpin to see a card above the caret. Tab takes the underlined words that cover the typed keys. In a web editor, Tab first lets the input method commit its highlighted candidate. Once its candidate list closes, Tako Tab keeps any matching text and inserts the rest of the underlined unit. If it cannot verify the composition or replace text in that editor, the input method keeps its candidates. With completion recording enabled, Recent Completions shows the keys, selected reading, suggested text and Tab outcome.
- **Screen context:** On-device Vision OCR (Chinese and English) captures the window during typing pauses, excludes the focused input field, groups columns so the text right above the cursor comes last, and passes raw text to the model (upstream's sanitizer and clipboard reader are removed).
- **Stable window & refills:** Shows a fixed token window (8 tokens by default), streaming each finished word as it decodes (~28 ms median to the first word with Gemma 4 E4B on an M4 Max). Refills continue directly from the model's last token with the prompt frozen, while the KV cache survives retyped words and cancelled reads.
- **Output hygiene & testing:** A seam guard catches typos and awkward mid-word joins while treating on-screen words as known. Debug recording logs exact prompts, token timings, and post-hoc kept/deleted outcomes into a local replay harness (`scripts/phrase_eval.py`), backed by real-keystroke end-to-end ghost tests and a TLA+ model of the suggestion state machine.

</details>

<details>
<summary><strong>Build from source & local development</strong></summary>

<br />

Requires Xcode, Command Line Tools, and an Apple Development signing identity (a free Personal Team works). Apple silicon is strongly recommended for local model speed.

```bash
git clone https://github.com/MrVPlusOne/tako-tab.git
cd tako-tab
scripts/dev-setup.sh          # writes your signing team to Config/Signing.local.xcconfig
COTABBY_SIGNING_IDENTITY="Apple Development: you@example.com (XXXXXXXXXX)" \
  scripts/build_and_run.sh verify Release
```

This builds the **Tako Tab** scheme, signs it with your certificate so macOS permissions survive rebuilds, and installs it as `~/Library/Application Support/Tako Tab/Development/Tako Tab.app`. Every checkout installs to that same path so macOS does not re-prompt for screen-capture approval.

To open the pinned dependency workspace in Xcode:

```bash
scripts/prepare_cotabby_workspace.sh
open build/cotabby-dependencies/Cotabby.xcworkspace
```

Use the **Tako Tab** scheme for local app runs (`Cotabby` is kept as the unit-test host and CI compile target). See [ARCHITECTURE.md](ARCHITECTURE.md) for the suggestion pipeline and [CONTRIBUTING.md](CONTRIBUTING.md) for build and test details. General improvements not specific to this fork belong upstream in [Cotabby](https://github.com/FuJacob/cotabby).

</details>

## Credits & License

Tako Tab is maintained by [@MrVPlusOne](https://github.com/MrVPlusOne) as a fork of [Cotabby](https://github.com/FuJacob/cotabby), originally created by [@FuJacob](https://github.com/FuJacob) and maintained with [@akramj13](https://github.com/akramj13) (previously [@jam-cai](https://github.com/jam-cai)).

Built on [llama.cpp](https://github.com/ggerganov/llama.cpp), [CotabbyInference](https://github.com/FuJacob/cotabbyinference), [LaunchAtLogin](https://github.com/sindresorhus/LaunchAtLogin-Modern), [swift-log](https://github.com/apple/swift-log), Apple's Vision/Accessibility frameworks, and [SymSpell](https://github.com/wolfgarbe/SymSpell)'s frequency dictionaries (MIT; from Google Ngrams CC BY 3.0 and SCOWL/Hunspell).

Licensed under the [GNU Affero General Public License v3.0](LICENSE). Third-party notices are in [THIRD_PARTY_LICENSES.md](THIRD_PARTY_LICENSES.md).
