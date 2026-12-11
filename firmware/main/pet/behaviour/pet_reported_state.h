/* SPDX-License-Identifier: MIT */
#pragma once

#include "pet_face_behaviour_controller.h"

#include <atomic>
#include <cstdint>

namespace pet::behaviour {

// Controller state only: it is not a confirmed emotion, display, or servo position.
enum class PetReportedState : uint8_t { Unknown, Awake, Sleeping, Waking };

[[nodiscard]] inline PetReportedState reportState(PetFaceBehaviourState state)
{
    switch (state) {
        case PetFaceBehaviourState::Awake:
        case PetFaceBehaviourState::Happy: return PetReportedState::Awake;
        case PetFaceBehaviourState::Sleepy: return PetReportedState::Sleeping;
        case PetFaceBehaviourState::Waking: return PetReportedState::Waking;
    }
    return PetReportedState::Unknown;
}

[[nodiscard]] inline const char* reportedStateName(PetReportedState state)
{
    switch (state) {
        case PetReportedState::Unknown: return "unknown";
        case PetReportedState::Awake: return "awake";
        case PetReportedState::Sleeping: return "sleeping";
        case PetReportedState::Waking: return "waking";
    }
    return nullptr;
}

// A single latest-value mailbox bounds memory even across long outages. It is
// deliberately not a durable event history: fast intermediate transitions can
// coalesce. The network task requests a fresh snapshot on every connection.
inline std::atomic<PetReportedState> petReportedState{PetReportedState::Unknown};

class PetStateSync {
public:
    void requestSnapshot() { enabled_ = true; has_sent_ = false; }
    [[nodiscard]] bool needsSend(PetReportedState current) const
    {
        return enabled_ && (!has_sent_ || current != last_sent_);
    }
    void sent(PetReportedState state) { last_sent_ = state; has_sent_ = true; }
private:
    bool enabled_ = false;
    bool has_sent_ = false;
    PetReportedState last_sent_ = PetReportedState::Unknown;
};

}  // namespace pet::behaviour
