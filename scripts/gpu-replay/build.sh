#!/bin/bash
# Builds tako-tab-replay on a Linux machine with the CUDA toolkit: fetches CotabbyInference at the
# revision project.yml pins and llama.cpp at the release its Package.swift names, then builds with
# CUDA. Reruns reuse the sources and the build tree.
#
#   scripts/gpu-replay/build.sh
#
# COTABBY_INFERENCE_REVISION overrides the pin (for a copy of this directory outside the repo),
# CUDA_ARCHITECTURES the GPU architectures (default: the GPUs of this machine, which needs
# CMake 3.24 or later; e.g. 90 for H100), GPU_REPLAY_SRC where sources go, GPU_REPLAY_JOBS the
# build parallelism.
set -euo pipefail
cd "$(dirname "$0")"
revision=${COTABBY_INFERENCE_REVISION:-$(grep -A2 'cotabbyinference.git' ../../project.yml 2>/dev/null \
  | grep -o 'revision: *[0-9a-f]*' | awk '{print $2}')}
[ -n "$revision" ] || { echo "No CotabbyInference revision: run from the repo or set COTABBY_INFERENCE_REVISION" >&2; exit 1; }
SRC=${GPU_REPLAY_SRC:-$PWD/src}
mkdir -p "$SRC"

inference=$SRC/cotabbyinference-$revision
if [ ! -d "$inference" ]; then
  git clone -q https://github.com/FuJacob/cotabbyinference.git "$inference.tmp"
  git -C "$inference.tmp" checkout -q "$revision"
  mv "$inference.tmp" "$inference"
fi
# The app links the xcframework of this llama.cpp release; build the same release from source.
tag=$(grep -o 'releases/download/b[0-9]*/' "$inference/Package.swift" | cut -d/ -f3)
llama=$SRC/llama.cpp-$tag
[ -d "$llama" ] || git clone -q --depth 1 --branch "$tag" https://github.com/ggml-org/llama.cpp.git "$llama"

export PATH=/usr/local/cuda/bin:$PATH
build=build-$tag-${revision:0:12}
cmake -S . -B "$build" -DCMAKE_BUILD_TYPE=Release -DGGML_CUDA=ON -DCMAKE_CUDA_ARCHITECTURES="${CUDA_ARCHITECTURES:-native}" \
  -DGGML_NATIVE=OFF -DLLAMA_SOURCE_DIR="$llama" -DCOTABBY_INFERENCE_SOURCE_DIR="$inference" > "$build.configure.log"
cmake --build "$build" --target tako-tab-replay -j "${GPU_REPLAY_JOBS:-$(nproc)}" > "$build.log" 2>&1 \
  || { tail -30 "$build.log"; exit 1; }
ln -sfn "$build/tako-tab-replay" tako-tab-replay
echo "built $PWD/tako-tab-replay (llama.cpp $tag, CotabbyInference ${revision:0:12})"
