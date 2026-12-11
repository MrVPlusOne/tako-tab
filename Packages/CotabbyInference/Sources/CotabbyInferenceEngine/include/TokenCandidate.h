#pragma once
#include <cstdint>

/// One candidate for the next token: its id and log-probability under the full distribution.
struct TokenCandidate {
    int32_t token;
    float logprob;
};
