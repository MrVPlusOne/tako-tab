# Phrase replay on a GPU machine

The in-app replay (`scripts/phrase_eval.py run`, `PhrasePredictionEvalTests`) scores a model on
real completions by running Tako Tab's own suggestion pipeline at every word of every phrase. On
the Mac the model step takes nearly all of the time: 10 minutes for Qwen3.5 2B on the 714-phrase
English corpus, 35 for a 9B model, more with longer context. This directory moves that step to a
Linux GPU machine and leaves everything else where it is:

1. **Export (Mac, no model, about a minute after the build).** `phrase_eval.py run
   --export-requests <new dir>` runs the replay with a recorder in place of the model
   (`CotabbyTests/Evals/RecordedReplayRuntime.swift`). It writes `requests.jsonl`, every distinct
   generation request in replay order (the exact prompt after Tako Tab's prompt building, screen
   text included, and the generation options), and `runtime.json`, the runtime constants. The
   prompt does not depend on the model, so one export serves every model compared on it; export
   again for each corpus, token limit or context variant (anything that changes the prompt or the
   options).
2. **Decode (GPU).** `tako-tab-replay` decodes the export with the app's own native engine
   (CotabbyInference at the revision `project.yml` pins, on the llama.cpp release it links, built
   for CUDA) and the decode loop of `LlamaRuntimeCore`, ported to C++ in `replay.cpp`: token
   healing, prompt truncation, prompt-cache reuse within a phrase, stopping, the token budget.
   Sampling is the app's (same sampler chain and seed; llama.cpp's sampler draws the same way under
   libstdc++ as under libc++). `run_gpus.sh` spreads the export's phrases over every GPU.
3. **Score (Mac, no model, about a minute).** `phrase_eval.py run --recorded-outputs <run dir>`
   runs the replay again, answering each request with the recorded output, so normalization, the
   seam guard, the window and the scoring are the app's Swift code, as in a native run. The report
   is an ordinary `report.json`; compare it and estimate keystrokes saved from it as usual. A
   request missing from the outputs (another export, other settings, changed prompt code) fails
   the run.

Latency in a recorded run's report means nothing (there is no model); the GPU runner records each
request's decode time in `outputs.jsonl`, and on the Mac measure latency with a native run.

## Agreement with the Mac

Measured December 2026 on the user's real completions (`--context screen --token-limit 8`), the
same export decoded on 8 H100s and natively on an M4 Max, both scored by the Mac's Swift code:

| Corpus | Qwen3.5 2B | Gemma 4 E4B | Qwen3.5 9B | Gemma 4 26B-A4B |
|---|---|---|---|---|
| English phrases, word mode (3,371 checkpoints) | 32.25 → 32.13% | 32.54 → 32.33% | 33.08 → 32.87% | 32.99 → 32.99% |
| Chinese phrases, word mode (435) | 27.36 → 27.13% | 27.36 → 25.98% | 27.59 → 28.51% | 29.20 → 28.74% |
| English fields, tab mode (15,724) | 34.12 → 33.92% | | | 37.12 → 36.95% |

Next-word accuracy, Mac → GPU: within 0.21 points in English, within 6 of 435 checkpoints in
Chinese, with the models in the same order. Single predictions differ more: the same suggestion is
shown at 56–70% of checkpoints, and the first word matches at 87–95%. That is floating-point
behavior, not the port: decoding the same export twice on the GPU, with and without prompt-cache
reuse (which changes nothing but the order of floating-point work), disagrees about as much (Qwen3.5
2B: 68% identical output and 94.5% identical first word, against 62% and 93% between Mac and GPU). At
temperature 0.1 a near-tie between two tokens is decided by the last bits of the logits. So compare
models and contexts by suite scores on the GPU, not prediction by prediction against a Mac run, and
rerun this check after bumping the CotabbyInference revision or porting a change to the decode loop
(`phrase_eval.py compare` prints the share of predictions that showed the same suggestion).

## Speed

Wall time on one machine with 8 NVIDIA H100s, model loading included, against the native replay on an M4 Max:

| Run | GPU | Mac |
|---|---|---|
| Qwen3.5 2B, English phrases (3,361 requests) | 35 s | 10 min |
| Qwen3.5 9B, English phrases | 87 s | 35 min |
| Gemma 4 26B-A4B, English phrases | 112 s | 20 min |
| Qwen3.5 2B, English fields (15,706 requests) | 3.5 min | 31 min |
| Gemma 4 26B-A4B, English fields | 4.6 min | |

Scoring a GPU run on the Mac takes 5–90 seconds. The gain is parallelism: decoding one request is
latency-bound (about 78 ms for Qwen3.5 2B on one H100, 2.3 times the Mac), and phrases are
independent. Two processes per GPU were fastest (35 s, against 44 s with one and 58 s with eight).

## Use

The corpus is your own typing and screen text: keep exports and outputs in a private directory on
the GPU machine, never on shared storage, and delete them when the comparison is done.

```bash
# Mac: export (the test host loads no model)
python3 scripts/phrase_eval.py run --corpus <corpus.json> --context screen --token-limit 8 --workers 1 \
  --workspace build/cotabby-dependencies/Cotabby.xcworkspace --export-requests ~/tmp/replay-exports/<name>

# GPU machine (Linux, CUDA toolkit, a clone of this repo): build once, about 2 minutes
scripts/gpu-replay/build.sh

# GPU machine: copy the export there, then decode it (models are the same GGUF files the app
# downloads; check their SHA-256 against the Mac's)
scripts/gpu-replay/run_gpus.sh <model.gguf> <export dir> <new run dir> [processes per GPU]

# Mac again: copy the run directory back and score it
python3 scripts/phrase_eval.py run --corpus <corpus.json> --context screen --token-limit 8 --workers 1 \
  --workspace build/cotabby-dependencies/Cotabby.xcworkspace --skip-build --recorded-outputs <run dir>
```

Run the export and the scoring with the same corpus and options (mode, token limit, context scale)
as each other; a mismatch shows up as requests with no recorded output. On a cluster, run
`run_gpus.sh` inside a job that has the node's GPUs; it uses every GPU `nvidia-smi` lists.

`GPU_REPLAY_ARGS=--no-reuse` reads every prompt from scratch instead of reusing the cache within a
phrase: a check of the cache-reuse port, which should change nothing but floating-point paths.

When `LlamaRuntimeCore`'s decode loop, `TokenHealingPlan`, `TokenHealingBuffer` or
`DecodeStopPolicy` change, change `replay.cpp` to match (each part names the Swift it ports).
