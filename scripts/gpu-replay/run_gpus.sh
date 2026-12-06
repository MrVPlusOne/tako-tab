#!/bin/bash
# Runs on the GPU machine: run_gpus.sh <model.gguf> <export-dir> <out-dir> [processes-per-GPU]
# Splits the export's groups over every visible GPU (several processes per GPU keep a small model's
# GPU busy: single-sequence decoding is latency-bound; two was fastest), then joins the shards into
# <out-dir>/outputs.jsonl and records the run in <out-dir>/run.json.
set -euo pipefail
cd "$(dirname "$0")"
model=$1; export_dir=$2; out=$3; per_gpu=${4:-2}
[ -e "$out" ] && { echo "$out exists; choose a new output directory" >&2; exit 1; }
mkdir -p "$out"
gpus=$(nvidia-smi -L | wc -l)
shards=$((gpus * per_gpu))
start=$(date +%s.%N)
pids=()
for ((i = 0; i < shards; i++)); do
  CUDA_VISIBLE_DEVICES=$((i % gpus)) ./tako-tab-replay --model "$model" --export "$export_dir" \
    --out "$out/shard-$i.jsonl" --shard "$i/$shards" ${GPU_REPLAY_ARGS:-} 2> "$out/shard-$i.log" &
  pids+=($!)
done
status=0
for pid in "${pids[@]}"; do wait "$pid" || status=1; done
end=$(date +%s.%N)
cat "$out"/shard-*.log
[ $status -eq 0 ] || { echo "a shard failed" >&2; exit 1; }
cat "$out"/shard-*.jsonl > "$out/outputs.jsonl"
rm "$out"/shard-*.jsonl
requests=$(wc -l < "$out/outputs.jsonl")
python3 - "$out/run.json" <<EOF
import json, sys
json.dump({"model": "$model", "modelSHA256": "$(sha256sum "$model" | cut -d' ' -f1)",
           "export": "$export_dir", "requests": $requests, "gpus": $gpus, "processesPerGPU": $per_gpu,
           "gpu": "$(nvidia-smi --query-gpu=name --format=csv,noheader | head -1)",
           "node": "$(hostname)", "wallSeconds": round($end - $start, 1),
           "replayArgs": "${GPU_REPLAY_ARGS:-}"}, open(sys.argv[1], "w"), indent=1)
EOF
echo "$requests requests in $(python3 -c "print(round($end - $start, 1))") s on $gpus GPUs: $out"
