/* SPDX-License-Identifier: MIT */
#pragma once

#include <cstdint>

namespace pet::audio {

/** Bounded voice-turn segmentation policy. Caller supplies measured microphone
 * energy; this class neither captures nor transmits audio. A session ends after
 * 60 seconds without detected speech, including before its first utterance.
 */
class PetVoiceActivity {
public:
    static constexpr uint16_t kVoiceMeanAbsolute = 900;
    static constexpr uint32_t kSilenceToEndTurnMs = 1000;
    static constexpr uint32_t kSessionInactivityMs = 60000;
    // Independent privacy fail-safe while VAD is being validated on hardware.
    static constexpr uint32_t kSessionMaximumMs = 120000;
    static constexpr uint32_t kMaxTurnMs = 20000;

    enum class Event : uint8_t { None, TurnStarted, TurnEnded, SessionExpired };

    void start(uint32_t now_ms);
    void stop();
    [[nodiscard]] Event update(uint32_t now_ms, uint16_t mean_absolute);
    [[nodiscard]] Event updateSpeech(uint32_t now_ms, bool speech);
    [[nodiscard]] bool listening() const { return active_; }
    [[nodiscard]] bool inTurn() const { return in_turn_; }

private:
    bool active_ = false;
    bool in_turn_ = false;
    uint32_t session_started_ms_ = 0;
    uint32_t last_voice_ms_ = 0;
    uint32_t turn_started_ms_ = 0;
};

}  // namespace pet::audio
