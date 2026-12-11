# Builds `tako-tab-replay`: the app's native inference engine (CotabbyInference) and a
# driver that decodes exported replay requests the way LlamaRuntimeCore does, on Linux with CUDA.
# build.sh uses the in-tree engine and fetches the llama.cpp release the app links.
cmake_minimum_required(VERSION 3.22)
project(tako_tab_gpu_replay C CXX)

set(CMAKE_CXX_STANDARD 17)
set(CMAKE_CXX_STANDARD_REQUIRED ON)

set(LLAMA_SOURCE_DIR "" CACHE PATH "llama.cpp checkout at the tag CotabbyInference's Package.swift names")
set(COTABBY_INFERENCE_SOURCE_DIR "" CACHE PATH "CotabbyInference source package used by the app")
if(NOT EXISTS "${LLAMA_SOURCE_DIR}/include/llama.h" OR
   NOT EXISTS "${COTABBY_INFERENCE_SOURCE_DIR}/Sources/CotabbyInferenceEngine/CotabbyInferenceEngine.cpp")
    message(FATAL_ERROR "Set LLAMA_SOURCE_DIR and COTABBY_INFERENCE_SOURCE_DIR (build.sh does)")
endif()

# Only the libraries: the app links the same two (llama and ggml) from llama.cpp's xcframework.
set(LLAMA_BUILD_COMMON OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TESTS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_TOOLS OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_EXAMPLES OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_SERVER OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_APP OFF CACHE BOOL "" FORCE)
set(LLAMA_BUILD_UI OFF CACHE BOOL "" FORCE)
set(LLAMA_OPENSSL OFF CACHE BOOL "" FORCE)
set(BUILD_SHARED_LIBS OFF CACHE BOOL "" FORCE)
add_subdirectory("${LLAMA_SOURCE_DIR}" llama.cpp EXCLUDE_FROM_ALL)

set(ENGINE_DIR "${COTABBY_INFERENCE_SOURCE_DIR}/Sources/CotabbyInferenceEngine")
add_executable(tako-tab-replay
    replay.cpp
    "${ENGINE_DIR}/CotabbyInferenceEngine.cpp"
    "${ENGINE_DIR}/ConstrainedLogits.cpp"
    "${ENGINE_DIR}/TokenHealing.cpp")
# `compat` stands in for the Apple-only pieces the engine includes: Swift's bridging header and the
# xcframework's `<llama/...>` module paths.
target_include_directories(tako-tab-replay PRIVATE
    compat "${ENGINE_DIR}/include" "${ENGINE_DIR}" "${LLAMA_SOURCE_DIR}/vendor")
target_link_libraries(tako-tab-replay PRIVATE llama ggml)
