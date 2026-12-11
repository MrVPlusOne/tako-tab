#pragma once

#include "include/TokenCandidate.h"
#include <vector>

namespace cotabby {
float logNormalizer(const float* logits, int size);

/// Takes the strongest legal extensions in each beam group without renormalizing the mask.
/// The caller owns the logits row and the packed ID groups for the duration of this call.
std::vector<TokenCandidate> scoreTokenGroups(const float* logits, int size, const int32_t* tokens,
        int32_t token_count, const int32_t* ends, int32_t group_count, int32_t per_group, float minimum_logprob);
} // namespace cotabby
