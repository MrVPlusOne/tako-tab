#!/bin/bash
# Runs on the GPU machine: fetches CotabbyInference at the
# revision project.yml pins and llama.cpp at the release its Package.swift names, then builds
# tako-tab-replay with CUDA for the H100s (sm_90). Reruns reuse the sources and the build tree.
set -euo pipefail
cd "$(dirname "$0")"
source pins.env
SRC=${GPU_REPLAY_SRC:-$PWD/src}
mkdir -p "$SRC"

inference=$SRC/cotabbyinference-$COTABBY_INFERENCE_REVISION
if [ ! -d "$inference" ]; then
  git clone -q https://github.com/FuJacob/cotabbyinference.git "$inference.tmp"
  git -C "$inference.tmp" checkout -q "$COTABBY_INFERENCE_REVISION"
  mv "$inference.tmp" "$inference"
fi
# The app links the xcframework of this llama.cpp release; build the same release from source.
tag=$(grep -o 'releases/download/b[0-9]*/' "$inference/Package.swift" | cut -d/ -f3)
llama=$SRC/llama.cpp-$tag
[ -d "$llama" ] || git clone -q --depth 1 --branch "$tag" https://github.com/ggml-org/llama.cpp.git "$llama"

export PATH=/usr/local/cuda/bin:$PATH
build=build-$tag-${COTABBY_INFERENCE_REVISION:0:12}
cmake -S . -B "$build" -DCMAKE_BUILD_TYPE=Release -DGGML_CUDA=ON -DCMAKE_CUDA_ARCHITECTURES=90 \
  -DGGML_NATIVE=OFF -DLLAMA_SOURCE_DIR="$llama" -DCOTABBY_INFERENCE_SOURCE_DIR="$inference" > "$build.configure.log"
cmake --build "$build" --target tako-tab-replay -j "${GPU_REPLAY_JOBS:-32}" > "$build.log" 2>&1 \
  || { tail -30 "$build.log"; exit 1; }
ln -sfn "$build/tako-tab-replay" tako-tab-replay
echo "built $PWD/tako-tab-replay (llama.cpp $tag, CotabbyInference ${COTABBY_INFERENCE_REVISION:0:12})"
