/* SPDX-License-Identifier: MIT */
#pragma once

#include <pet/protocol/pet_intent_contract.generated.h>

#include <atomic>
#include <cstdint>

namespace pet::behaviour {

// Semantic expressions are a fixed whitelist, not arbitrary animation IDs.
using PetExpression = pet::protocol::Expression;

struct PetExpressionRequest {
    PetExpression expression = PetExpression::Idle;
    uint32_t duration_ms = 0;
};

inline constexpr uint32_t kMinExpressionDurationMs = pet::protocol::kMinExpressionDurationMs;
inline constexpr uint32_t kMaxExpressionDurationMs = pet::protocol::kMaxExpressionDurationMs;

[[nodiscard]] inline bool validExpressionRequest(const PetExpressionRequest& request)
{
    if (request.duration_ms < kMinExpressionDurationMs || request.duration_ms > kMaxExpressionDurationMs) return false;
    return pet::protocol::expressionName(request.expression) != nullptr;
}

[[nodiscard]] inline const char* expressionGoalId(PetExpression expression)
{
    return pet::protocol::expressionName(expression);
}

enum class PetExpressionSubmitResult : uint8_t { Queued, Busy, Invalid };

// A single pending request, shared by a producer and the pet app task. Calls
// never wait: lock contention or an occupied slot is reported as Busy.
class PetExpressionMailbox {
public:
    [[nodiscard]] PetExpressionSubmitResult submit(const PetExpressionRequest& request)
    {
        if (!validExpressionRequest(request)) return PetExpressionSubmitResult::Invalid;
        if (lock_.test_and_set(std::memory_order_acquire)) return PetExpressionSubmitResult::Busy;
        const bool was_pending = pending_;
        if (!was_pending) {
            request_ = request;
            pending_ = true;
        }
        lock_.clear(std::memory_order_release);
        return was_pending ? PetExpressionSubmitResult::Busy : PetExpressionSubmitResult::Queued;
    }

    [[nodiscard]] bool take(PetExpressionRequest& request)
    {
        if (lock_.test_and_set(std::memory_order_acquire)) return false;
        const bool had_request = pending_;
        if (had_request) {
            request = request_;
            pending_ = false;
        }
        lock_.clear(std::memory_order_release);
        return had_request;
    }

private:
    std::atomic_flag lock_ = ATOMIC_FLAG_INIT;
    PetExpressionRequest request_{};
    bool pending_ = false;
};

}  // namespace pet::behaviour
