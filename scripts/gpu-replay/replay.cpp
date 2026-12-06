// tako-tab-replay: decodes exported replay requests the way Tako Tab's LlamaRuntimeCore does.
//
// The Mac exports every generation request the in-app replay makes (scripts/phrase_eval.py run
// --export-requests): the exact prompt text and the generation options, in replay order, grouped
// by the prompt-cache resets between phrases. This program runs those requests through the app's
// own native engine (CotabbyInferenceEngine, built from the pinned source with CUDA) and writes the
// raw decode of each; the Mac then scores them with the app's Swift code (--recorded-outputs).
//
// What is ported from Swift, and from where (keep in step when those change):
//   - prompt preparation: LlamaRuntimeCore.preparedPrompt and TokenHealingPlan (the plan's word
//     extent comes precomputed from Swift as `trailingWordBytes`, so no Unicode tables are needed);
//   - prompt-cache reuse: LlamaRuntimeCore.obtainAutocompleteSequence and reusableTokenCount;
//   - the decode loop: LlamaRuntimeCore.runEngineSampledDecode, TokenHealingBuffer and
//     DecodeStopPolicy.
// Reusing the cache changes only the floating-point path of a prompt read, not what is decoded, so
// --no-reuse (a fresh read per request) is a valid check of the port.
//
//   tako-tab-replay --model M.gguf --export DIR --out OUT.jsonl [--shard I/N] [--no-reuse]
//
// DIR holds runtime.json (the runtime constants) and requests.jsonl. Shards split by group, so a
// group's cache reuse is the same as on the Mac; OUT holds one JSON line per request of the shard.

#include "CotabbyInferenceEngine.h"

#include <nlohmann/json.hpp>

#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <fstream>
#include <iostream>
#include <optional>
#include <string>
#include <vector>

using json = nlohmann::json;
using Bytes = std::vector<uint8_t>;

namespace {

struct Runtime {
    int contextWindowTokens = 0;
    int batchSize = 0;
    int gpuLayerCount = -1;
    int maximumHealedTokenBytes = 0;
    int tailRereadTokens = 0;
    int checkpointReplayTokens = 0;
    std::vector<std::string> stopMarkers;
};

struct Options {
    int maxPredictionTokens = 0;
    double temperature = 0, topP = 0, minP = 0, repetitionPenalty = 0;
    int topK = 0;
    uint32_t seed = 0;
    bool singleLine = false, forceWordContinuation = false, stopAtArgmaxEOG = true, computesLogprob = false;

    // LlamaRuntimeCore.SamplingFingerprint: what the native sampler chain is built from.
    bool sameSampler(const Options& other) const {
        return temperature == other.temperature && topK == other.topK && topP == other.topP &&
               minP == other.minP && repetitionPenalty == other.repetitionPenalty &&
               seed == other.seed && singleLine == other.singleLine;
    }

    SamplingConfig samplingConfig() const {
        SamplingConfig config{};
        config.temperature = static_cast<float>(temperature);
        config.top_k = topK;
        config.top_p = static_cast<float>(topP);
        config.min_p = static_cast<float>(minP);
        config.repetition_penalty = static_cast<float>(repetitionPenalty);
        config.seed = seed;
        config.single_line = singleLine;
        return config;
    }
};

struct Request {
    std::string key;
    int group = 0;
    std::string prompt;
    std::optional<int> trailingWordBytes;
    Options options;
};

struct PreparedPrompt {
    Bytes promptBytes;
    std::vector<int32_t> promptTokens;
    Bytes healingPrefix;
};

struct CachedSequence {
    int32_t id = -1;
    Bytes promptBytes;
    std::vector<int32_t> promptTokens;
    Options sampler;
};

struct GenerationError {
    std::string message;
};

Bytes bytesOf(const std::string& text) { return Bytes(text.begin(), text.end()); }

bool endsWith(const Bytes& text, const Bytes& suffix) {
    return suffix.size() <= text.size() && std::equal(suffix.begin(), suffix.end(), text.end() - suffix.size());
}

bool containsLineBreak(const Bytes& bytes) {
    return std::any_of(bytes.begin(), bytes.end(), [](uint8_t b) { return b == '\n' || b == '\r'; });
}

template <typename T>
size_t commonPrefixCount(const std::vector<T>& a, const std::vector<T>& b) {
    size_t i = 0;
    while (i < a.size() && i < b.size() && a[i] == b[i]) ++i;
    return i;
}

// Strict UTF-8 validation, as Swift's `String(bytes:encoding: .utf8)` decides whether the visible
// bytes form a complete string yet (an unfinished scalar at the end is invalid until completed).
bool isValidUTF8(const Bytes& s) {
    size_t i = 0;
    while (i < s.size()) {
        const uint8_t c = s[i];
        int extra;
        uint32_t cp;
        if (c < 0x80) { ++i; continue; }
        else if ((c & 0xE0) == 0xC0) { extra = 1; cp = c & 0x1F; }
        else if ((c & 0xF0) == 0xE0) { extra = 2; cp = c & 0x0F; }
        else if ((c & 0xF8) == 0xF0) { extra = 3; cp = c & 0x07; }
        else return false;
        if (i + extra >= s.size()) return false;
        for (int k = 1; k <= extra; ++k) {
            if ((s[i + k] & 0xC0) != 0x80) return false;
            cp = (cp << 6) | (s[i + k] & 0x3F);
        }
        if ((extra == 1 && cp < 0x80) || (extra == 2 && cp < 0x800) || (extra == 3 && cp < 0x10000) ||
            cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) return false;
        i += extra + 1;
    }
    return true;
}

// TokenHealingBuffer: separates the replay of the healed prompt bytes from the visible text.
struct HealingBuffer {
    Bytes remainingReplay;
    Bytes visibleBytes;
    std::string text;
    bool mismatch = false;

    bool replayComplete() const { return !mismatch && remainingReplay.empty(); }

    // Returns true when the visible text changed (Swift returns the new text, or nil).
    bool append(const Bytes& tokenBytes) {
        if (mismatch) return false;
        const size_t replayCount = std::min(remainingReplay.size(), tokenBytes.size());
        if (!std::equal(tokenBytes.begin(), tokenBytes.begin() + replayCount, remainingReplay.begin())) {
            mismatch = true;
            visibleBytes.clear();
            text.clear();
            return false;
        }
        remainingReplay.erase(remainingReplay.begin(), remainingReplay.begin() + replayCount);
        if (!remainingReplay.empty()) return false;
        if (tokenBytes.size() == replayCount) return false;
        visibleBytes.insert(visibleBytes.end(), tokenBytes.begin() + replayCount, tokenBytes.end());
        if (!isValidUTF8(visibleBytes)) return false;
        text.assign(visibleBytes.begin(), visibleBytes.end());
        return true;
    }
};

class Replayer {
public:
    Replayer(const Runtime& runtime, bool reuse) : runtime_(runtime), reuse_(reuse) {}

    bool load(const std::string& model) {
        return engine_.loadModel(model.c_str(), runtime_.gpuLayerCount, runtime_.contextWindowTokens,
                                 runtime_.batchSize) == EngineStatus::ok;
    }

    // LlamaSuggestionEngine.resetCachedGenerationContext -> LlamaRuntimeCore.resetPromptCache.
    void resetPromptCache() { destroyCachedSequence(); }

    json generate(const Request& request) {
        const auto start = std::chrono::steady_clock::now();
        json out = {{"key", request.key}};
        try {
            const PreparedPrompt prepared = prepare(request);
            const int32_t sequence = obtainSequence(prepared, request.options);
            decode(sequence, request.options, prepared.healingPrefix, out);
            out["promptTokens"] = prepared.promptTokens.size();
            out["reusedPromptTokens"] = lastReusedPromptTokens_;
        } catch (const GenerationError& error) {
            out["error"] = error.message;
        }
        out["milliseconds"] = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - start).count();
        return out;
    }

private:
    Bytes piece(int32_t token) const { return engine_.tokenPiece(token); }

    // LlamaRuntimeCore.preparedPrompt with TokenHealingPlan.
    PreparedPrompt prepare(const Request& request) {
        const Options& options = request.options;
        PreparedPrompt prepared;
        prepared.promptBytes = bytesOf(request.prompt);
        std::vector<int32_t> tokens = engine_.tokenize(request.prompt.c_str(), static_cast<int>(request.prompt.size()));
        if (tokens.empty()) throw GenerationError{"Tokenization returned no prompt tokens."};

        Bytes replay;
        if (!options.forceWordContinuation) {
            const size_t limit = static_cast<size_t>(runtime_.maximumHealedTokenBytes);
            const auto acceptable = [&](const Bytes& candidate) {
                return candidate.size() <= limit && endsWith(prepared.promptBytes, candidate) &&
                       !(options.singleLine && containsLineBreak(candidate));
            };
            if (tokens.size() > 1) {
                const Bytes candidate = piece(tokens.back());
                if (!candidate.empty() && acceptable(candidate)) {
                    tokens.pop_back();
                    replay = candidate;
                }
            }
            if (!replay.empty() && request.trailingWordBytes && static_cast<size_t>(*request.trailingWordBytes) <= limit) {
                const size_t needed = static_cast<size_t>(*request.trailingWordBytes);
                while (replay.size() < needed && tokens.size() > 1) {
                    const Bytes preceding = piece(tokens.back());
                    Bytes candidate = preceding;
                    candidate.insert(candidate.end(), replay.begin(), replay.end());
                    if (preceding.empty() || !acceptable(candidate)) break;
                    tokens.pop_back();
                    replay = candidate;
                }
            }
        }
        const int maxPromptTokens = std::max(1, runtime_.contextWindowTokens - options.maxPredictionTokens - static_cast<int>(replay.size()));
        const int overflow = std::max(0, static_cast<int>(tokens.size()) - maxPromptTokens);
        const int dropped = std::min(static_cast<int>(tokens.size()) - 1, (overflow + 255) / 256 * 256);
        prepared.promptTokens.assign(tokens.begin() + (overflow > 0 ? dropped : 0), tokens.end());
        prepared.healingPrefix = replay;
        return prepared;
    }

    static int reusableTokenCount(int commonTokenPrefix, int newPromptTokenCount, std::optional<int> checkpoint,
                                  int tailRereadTokens, int checkpointReplayTokens) {
        if (newPromptTokenCount <= 1) return 0;
        const int kept = std::min(commonTokenPrefix, newPromptTokenCount - 1);
        if (!checkpoint) return kept;
        const int tailKept = std::min(kept, newPromptTokenCount - tailRereadTokens);
        if (tailKept < *checkpoint || tailKept - *checkpoint > checkpointReplayTokens) return kept;
        return tailKept;
    }

    void armSequence(int32_t id, const PreparedPrompt& prepared, const Options& options) {
        engine_.setForceWordContinuation(id, prepared.healingPrefix.empty() && options.forceWordContinuation);
        engine_.setCompletionPrefix(id, prepared.healingPrefix.data(), static_cast<int>(prepared.healingPrefix.size()));
        engine_.setComputeLogprob(id, options.computesLogprob);
    }

    // LlamaRuntimeCore.obtainAutocompleteSequence.
    int32_t obtainSequence(const PreparedPrompt& prepared, const Options& options) {
        lastReusedPromptTokens_ = 0;
        if (reuse_ && cached_ && adoptSampling(options) &&
            commonPrefixCount(cached_->promptBytes, prepared.promptBytes) > 0) {
            const CacheDiagnostics diagnostics = engine_.getCacheDiagnostics(cached_->id);
            const int reusable = reusableTokenCount(
                static_cast<int>(commonPrefixCount(cached_->promptTokens, prepared.promptTokens)),
                static_cast<int>(prepared.promptTokens.size()),
                diagnostics.uses_partial_checkpoint ? std::optional<int>(diagnostics.checkpoint_position) : std::nullopt,
                runtime_.tailRereadTokens, runtime_.checkpointReplayTokens);
            if (reusable > 0 && engine_.trimKV(cached_->id, reusable)) {
                armSequence(cached_->id, prepared, options);
                std::vector<int32_t> remaining(prepared.promptTokens.begin() + reusable, prepared.promptTokens.end());
                const EngineStatus status = engine_.decodePrompt(cached_->id, remaining.data(),
                                                                 static_cast<int>(remaining.size()), reusable);
                if (status == EngineStatus::ok) {
                    cached_->promptBytes = prepared.promptBytes;
                    cached_->promptTokens = prepared.promptTokens;
                    lastReusedPromptTokens_ = reusable;
                    return cached_->id;
                }
                destroyCachedSequence();
                return buildFreshSequence(prepared, options);
            }
        }
        destroyCachedSequence();
        return buildFreshSequence(prepared, options);
    }

    bool adoptSampling(const Options& options) {
        if (cached_->sampler.sameSampler(options)) return true;
        if (!engine_.updateSampling(cached_->id, options.samplingConfig())) return false;
        cached_->sampler = options;
        return true;
    }

    int32_t buildFreshSequence(const PreparedPrompt& prepared, const Options& options) {
        const int32_t id = engine_.createSequence(options.samplingConfig());
        if (id < 0) throw GenerationError{"Unable to create inference sequence."};
        armSequence(id, prepared, options);
        std::vector<int32_t> tokens = prepared.promptTokens;
        if (engine_.decodePrompt(id, tokens.data(), static_cast<int>(tokens.size()), 0) != EngineStatus::ok) {
            engine_.destroySequence(id);
            throw GenerationError{"Prompt decoding failed."};
        }
        cached_ = CachedSequence{id, prepared.promptBytes, prepared.promptTokens, options};
        return id;
    }

    void destroyCachedSequence() {
        if (cached_) engine_.destroySequence(cached_->id);
        cached_.reset();
    }

    bool containsStopMarker(const std::string& text) const {
        if (text.find('<') == std::string::npos) return false;
        return std::any_of(runtime_.stopMarkers.begin(), runtime_.stopMarkers.end(),
                           [&](const std::string& marker) { return text.find(marker) != std::string::npos; });
    }

    // LlamaRuntimeCore.runEngineSampledDecode. `steps` is the visible text after each counted
    // token; Swift derives the token pieces from it exactly as the core does (by Characters).
    void decode(int32_t sequence, const Options& options, const Bytes& healingPrefix, json& out) {
        HealingBuffer buffer{healingPrefix, {}, {}, false};
        std::string generated;
        std::string stopReason = "budget_exhausted";
        int tokensGenerated = 0;
        json steps = json::array();
        json probabilities = json::array();
        const int bound = options.maxPredictionTokens + static_cast<int>(healingPrefix.size());
        for (int i = 0; i < bound; ++i) {
            const SampleResult result = engine_.sampleNext(sequence);
            if (result.was_cancelled) { stopReason = "engine_cancelled"; break; }
            if (result.is_eos) { stopReason = "eos"; break; }
            if (options.stopAtArgmaxEOG && result.argmax_is_eog) { stopReason = "argmax_eog"; break; }

            const bool replayWasComplete = buffer.replayComplete();
            const Bytes pieceBytes = result.piece && result.piece_length > 0
                ? Bytes(result.piece, result.piece + result.piece_length) : Bytes();
            buffer.append(pieceBytes);
            if (buffer.mismatch) { generated.clear(); stopReason = "healing_prefix_mismatch"; break; }
            if (!replayWasComplete && buffer.visibleBytes.empty()) continue;
            generated = buffer.text;
            steps.push_back(generated);
            probabilities.push_back(std::exp(static_cast<double>(result.logprob)));
            ++tokensGenerated;
            if (containsStopMarker(generated)) { stopReason = "scaffolding_marker"; break; }
            if (tokensGenerated >= options.maxPredictionTokens) break;
        }
        out["text"] = generated;
        out["steps"] = steps;
        out["probabilities"] = probabilities;
        out["stopReason"] = stopReason;
        out["reachedTokenLimit"] = stopReason == "budget_exhausted";
    }

    CotabbyInferenceEngine engine_;
    Runtime runtime_;
    bool reuse_;
    std::optional<CachedSequence> cached_;
    int lastReusedPromptTokens_ = 0;
};

Runtime readRuntime(const std::string& path) {
    std::ifstream stream(path);
    if (!stream) throw std::runtime_error("cannot read " + path);
    const json j = json::parse(stream);
    Runtime runtime;
    runtime.contextWindowTokens = j.at("contextWindowTokens");
    runtime.batchSize = j.at("batchSize");
    runtime.gpuLayerCount = j.at("gpuLayerCount");
    runtime.maximumHealedTokenBytes = j.at("maximumHealedTokenBytes");
    runtime.tailRereadTokens = j.at("tailRereadTokens");
    runtime.checkpointReplayTokens = j.at("checkpointReplayTokens");
    runtime.stopMarkers = j.at("stopMarkers").get<std::vector<std::string>>();
    return runtime;
}

Request parseRequest(const json& j) {
    Request request;
    request.key = j.at("key");
    request.group = j.at("group");
    request.prompt = j.at("prompt");
    if (j.contains("trailingWordBytes") && !j["trailingWordBytes"].is_null()) request.trailingWordBytes = j["trailingWordBytes"].get<int>();
    const json& o = j.at("options");
    Options& options = request.options;
    options.maxPredictionTokens = o.at("maxPredictionTokens");
    options.temperature = o.at("temperature");
    options.topK = o.at("topK");
    options.topP = o.at("topP");
    options.minP = o.at("minP");
    options.repetitionPenalty = o.at("repetitionPenalty");
    options.seed = o.at("seed");
    options.singleLine = o.at("singleLine");
    options.forceWordContinuation = o.at("forceWordContinuation");
    options.stopAtArgmaxEOG = o.at("stopAtArgmaxEOG");
    options.computesLogprob = o.at("computesLogprob");
    return request;
}

[[noreturn]] void usage() {
    std::cerr << "usage: tako-tab-replay --model M.gguf --export DIR --out OUT.jsonl [--shard I/N] [--no-reuse]\n";
    std::exit(2);
}

} // namespace

int main(int argc, char** argv) {
    std::string model, exportDir, outPath;
    int shard = 0, shards = 1;
    bool reuse = true;
    for (int i = 1; i < argc; ++i) {
        const std::string arg = argv[i];
        const auto value = [&]() -> std::string { if (i + 1 >= argc) usage(); return argv[++i]; };
        if (arg == "--model") model = value();
        else if (arg == "--export") exportDir = value();
        else if (arg == "--out") outPath = value();
        else if (arg == "--shard") {
            const std::string spec = value();
            if (std::sscanf(spec.c_str(), "%d/%d", &shard, &shards) != 2 || shards < 1 || shard < 0 || shard >= shards) usage();
        } else if (arg == "--no-reuse") reuse = false;
        else usage();
    }
    if (model.empty() || exportDir.empty() || outPath.empty()) usage();

    const Runtime runtime = readRuntime(exportDir + "/runtime.json");
    std::ifstream requests(exportDir + "/requests.jsonl");
    if (!requests) { std::cerr << "cannot read " << exportDir << "/requests.jsonl\n"; return 1; }
    std::ofstream out(outPath);
    if (!out) { std::cerr << "cannot write " << outPath << "\n"; return 1; }

    Replayer replayer(runtime, reuse);
    const auto loadStart = std::chrono::steady_clock::now();
    if (!replayer.load(model)) { std::cerr << "cannot load " << model << "\n"; return 1; }
    const double loadSeconds = std::chrono::duration<double>(std::chrono::steady_clock::now() - loadStart).count();

    const auto start = std::chrono::steady_clock::now();
    int count = 0, errors = 0;
    std::optional<int> group;
    std::string line;
    while (std::getline(requests, line)) {
        if (line.empty()) continue;
        const Request request = parseRequest(json::parse(line));
        if (request.group % shards != shard) continue;
        // The Mac resets the prompt cache between phrases (and context conditions).
        if (group != request.group) replayer.resetPromptCache();
        group = request.group;
        const json result = replayer.generate(request);
        errors += result.contains("error");
        out << result.dump() << '\n';
        ++count;
    }
    out.flush();
    const bool written = out.good();
    out.close();
    const double seconds = std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count();
    std::cerr << "shard " << shard << "/" << shards << ": " << count << " requests, " << errors << " errors, load "
              << loadSeconds << " s, decode " << seconds << " s\n";
    return written ? 0 : 1;
}
