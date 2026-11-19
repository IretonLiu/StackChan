/* SPDX-License-Identifier: MIT */
#pragma once

#include "pet_expression.h"

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <cstring>

namespace pet::behaviour {

inline constexpr size_t kPetCommandIdCapacity = pet::protocol::kMaxIdLength + 1;  // ASCII hex plus NUL.

enum class PetCommandStatus : uint8_t { Started, Busy, Invalid, Unsupported, Expired };
enum class PetCommandKind : uint8_t { Expression, Rest };

struct PetCommand {
    char id[kPetCommandIdCapacity]{};
    PetCommandKind kind = PetCommandKind::Expression;
    PetExpressionRequest request{};
    uint32_t received_ms = 0;
    uint32_t ttl_ms = 0;
    uint32_t session = 0;
};

struct PetCommandResult {
    char id[kPetCommandIdCapacity]{};
    PetCommandStatus status = PetCommandStatus::Invalid;
};

// One command and one result at a time. All methods are non-blocking; callers
// retry on contention. Session generation prevents old results from leaking
// into a new connection.
class PetCommandBridge {
public:
    enum class Finish : uint8_t { Stored, Retry, Obsolete };

    [[nodiscard]] bool startSession()
    {
        if (!lock()) return false;
        ++generation_;
        state_ = State::Idle;
        active_.store(true, std::memory_order_release);
        unlock();
        return true;
    }

    [[nodiscard]] bool endSession()
    {
        // Stop new work immediately even if the app is briefly holding the lock.
        active_.store(false, std::memory_order_release);
        if (!lock()) return false;
        ++generation_;
        state_ = State::Idle;
        unlock();
        return true;
    }

    [[nodiscard]] PetExpressionSubmitResult submit(PetCommand command)
    {
        if ((command.kind != PetCommandKind::Expression && command.kind != PetCommandKind::Rest) ||
            (command.kind == PetCommandKind::Expression && !validExpressionRequest(command.request)) ||
            command.ttl_ms < pet::protocol::kMinTtlMs || command.ttl_ms > pet::protocol::kMaxTtlMs)
            return PetExpressionSubmitResult::Invalid;
        if (!lock()) return PetExpressionSubmitResult::Busy;
        const bool busy = !active_.load(std::memory_order_acquire) || state_ != State::Idle;
        if (!busy) {
            command.session = generation_.load(std::memory_order_relaxed);
            command_ = command;
            state_ = State::Pending;
        }
        unlock();
        return busy ? PetExpressionSubmitResult::Busy : PetExpressionSubmitResult::Queued;
    }

    [[nodiscard]] bool take(PetCommand& command)
    {
        if (!lock()) return false;
        const bool ready = active_.load(std::memory_order_acquire) && state_ == State::Pending;
        if (ready) {
            command = command_;
            state_ = State::Processing;
        }
        unlock();
        return ready;
    }

    [[nodiscard]] bool isCurrent(const PetCommand& command) const
    {
        return active_.load(std::memory_order_acquire) &&
               generation_.load(std::memory_order_acquire) == command.session;
    }

    [[nodiscard]] Finish finish(const PetCommand& command, PetCommandStatus status)
    {
        if (!lock()) return Finish::Retry;
        const bool current = active_.load(std::memory_order_acquire) &&
                             generation_.load(std::memory_order_relaxed) == command.session && state_ == State::Processing;
        if (current) {
            std::memcpy(result_.id, command.id, sizeof(result_.id));
            result_.status = status;
            state_ = State::Result;
        }
        unlock();
        return current ? Finish::Stored : Finish::Obsolete;
    }

    [[nodiscard]] bool takeResult(PetCommandResult& result)
    {
        if (!lock()) return false;
        const bool ready = active_.load(std::memory_order_acquire) && state_ == State::Result;
        if (ready) {
            result = result_;
            state_ = State::Idle;
        }
        unlock();
        return ready;
    }

private:
    enum class State : uint8_t { Idle, Pending, Processing, Result };
    [[nodiscard]] bool lock() { return !lock_.test_and_set(std::memory_order_acquire); }
    void unlock() { lock_.clear(std::memory_order_release); }
    std::atomic_flag lock_ = ATOMIC_FLAG_INIT;
    std::atomic<uint32_t> generation_{0};
    std::atomic_bool active_{false};
    State state_ = State::Idle;
    PetCommand command_{};
    PetCommandResult result_{};
};

// C++17 inline instance: one fixed bridge shared by app and network tasks.
inline PetCommandBridge petCommandBridge;

}  // namespace pet::behaviour
