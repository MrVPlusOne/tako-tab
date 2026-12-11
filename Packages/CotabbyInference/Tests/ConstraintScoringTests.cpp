#include "../Sources/CotabbyInferenceEngine/ConstrainedLogits.h"
#include <cassert>
#include <cmath>
#include <vector>

int main() {
    // All the highest 1,000 logits are illegal. The best allowed token is still scored against
    // the whole distribution; an empty group does not hide the next group's answer.
    std::vector<float> logits(1005, 1.0f);
    logits[1000] = 0.1f;
    logits[1001] = -0.5f;
    logits[1002] = -100.0f;
    logits[1003] = 0.2f;
    logits[1004] = -1.0f;
    int32_t tokens[] = {1001, 1000, 1002, 1004, 1003};
    int32_t ends[] = {2, 2, 5};
    auto scored = cotabby::scoreTokenGroups(logits.data(), logits.size(), tokens, 5, ends, 3, 1, -12);
    assert(scored.size() == 2 && scored[0].token == 1000 && scored[1].token == 1003);
    const float expected = logits[1000] - cotabby::logNormalizer(logits.data(), logits.size());
    assert(std::fabs(scored[0].logprob - expected) < 1e-5f && expected < -6);
    auto all = cotabby::scoreTokenGroups(logits.data(), logits.size(), tokens, 5, ends, 3, 5, -12);
    assert(all.size() == 4); // the low-probability token is below the floor
    ends[1] = 1;
    assert(cotabby::scoreTokenGroups(logits.data(), logits.size(), tokens, 5, ends, 3, 2, -12).empty());
    ends[1] = 2;
    tokens[4] = 9000;
    assert(cotabby::scoreTokenGroups(logits.data(), logits.size(), tokens, 5, ends, 3, 2, -12).empty());
}
