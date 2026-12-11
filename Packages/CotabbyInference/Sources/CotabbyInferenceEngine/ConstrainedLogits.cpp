#include "ConstrainedLogits.h"
#include <algorithm>
#include <cmath>

namespace cotabby {
float logNormalizer(const float* logits, int size) {
    const float max_logit = *std::max_element(logits, logits + size);
    double sum = 0;
    for (int i = 0; i < size; ++i) sum += std::exp(static_cast<double>(logits[i] - max_logit));
    return max_logit + static_cast<float>(std::log(sum));
}

std::vector<TokenCandidate> scoreTokenGroups(const float* logits, int size, const int32_t* tokens,
        int32_t token_count, const int32_t* ends, int32_t group_count, int32_t per_group, float minimum_logprob) {
    std::vector<TokenCandidate> result;
    if (!logits || !tokens || !ends || size <= 0 || token_count <= 0 || group_count <= 0 ||
        per_group <= 0 || ends[group_count - 1] != token_count) return result;
    const float normalizer = logNormalizer(logits, size);
    const float floor = minimum_logprob + normalizer;
    int32_t start = 0;
    std::vector<int32_t> allowed;
    for (int32_t end_index = 0; end_index < group_count; ++end_index) {
        const int32_t end = ends[end_index];
        if (end < start || end > token_count) return {};
        allowed.clear();
        for (int32_t i = start; i < end; ++i) {
            const int32_t token = tokens[i];
            if (token < 0 || token >= size) return {};
            if (logits[token] >= floor) allowed.push_back(token);
        }
        const size_t kept = std::min(allowed.size(), static_cast<size_t>(per_group));
        std::partial_sort(allowed.begin(), allowed.begin() + kept, allowed.end(), [logits](int32_t a, int32_t b) {
            return logits[a] == logits[b] ? a < b : logits[a] > logits[b];
        });
        for (size_t i = 0; i < kept; ++i) result.push_back({allowed[i], logits[allowed[i]] - normalizer});
        start = end;
    }
    return result;
}
} // namespace cotabby
