#!/bin/bash
# Builds tako-tab-replay with the app's in-tree inference engine and its matching llama.cpp
# release, compiled for CUDA. COTABBY_INFERENCE_SOURCE_DIR can point at the package when this
# driver is copied elsewhere. GPU_REPLAY_SRC holds llama.cpp checkouts; GPU_REPLAY_JOBS and
# CUDA_ARCHITECTURES control CMake parallelism and target architectures.
set -euo pipefail
cd "$(dirname "$0")"
inference=${COTABBY_INFERENCE_SOURCE_DIR:-$PWD/../../Packages/CotabbyInference}
[ -f "$inference/Package.swift" ] || { echo "Missing inference package at $inference" >&2; exit 1; }
SRC=${GPU_REPLAY_SRC:-$PWD/src}
mkdir -p "$SRC"

# The app links the xcframework of this llama.cpp release; build the same release from source.
tag=$(grep -o 'releases/download/b[0-9]*/' "$inference/Package.swift" | cut -d/ -f3)
llama=$SRC/llama.cpp-$tag
[ -d "$llama" ] || git clone -q --depth 1 --branch "$tag" https://github.com/ggml-org/llama.cpp.git "$llama"

export PATH=/usr/local/cuda/bin:$PATH
build=build-$tag
cmake -S . -B "$build" -DCMAKE_BUILD_TYPE=Release -DGGML_CUDA=ON -DCMAKE_CUDA_ARCHITECTURES="${CUDA_ARCHITECTURES:-native}" \
  -DGGML_NATIVE=OFF -DLLAMA_SOURCE_DIR="$llama" -DCOTABBY_INFERENCE_SOURCE_DIR="$inference" > "$build.configure.log"
cmake --build "$build" --target tako-tab-replay -j "${GPU_REPLAY_JOBS:-$(nproc)}" > "$build.log" 2>&1 \
  || { tail -30 "$build.log"; exit 1; }
ln -sfn "$build/tako-tab-replay" tako-tab-replay
echo "built $PWD/tako-tab-replay (llama.cpp $tag, engine $inference)"
