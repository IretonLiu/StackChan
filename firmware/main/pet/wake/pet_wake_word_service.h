/* SPDX-License-Identifier: MIT */
#pragma once

#include <cstdint>

namespace pet::wake {

enum class PetWakeWordStatus : uint8_t {
    Stopped,
    Listening,
    Cooldown,
    Fault,
};

/**
 * Always-listening, pet-owned WakeNet service.
 *
 * Detection runs in audio tasks and only sets an atomic pending bit. App code
 * must consume that bit from its normal task before changing pet state, LVGL,
 * or hardware effects.
 */
class PetWakeWordService {
public:
    static constexpr const char* kPhrase = "Hi, Stack Chan";

    PetWakeWordService() = default;

    /** Initializes the AFE/model once, then begins listening. */
    bool start();
    /** Stops microphone capture and clears any buffered/detected audio. */
    void stop();
    /** Returns true exactly once per recognised wake phrase. */
    bool consumeDetected();
    [[nodiscard]] PetWakeWordStatus status() const;
    /** True while the capture task still owns the microphone/I2S input channel. */
    [[nodiscard]] bool inputActive() const;
};

}  // namespace pet::wake
