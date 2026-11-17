/* SPDX-License-Identifier: MIT */
#include "pet_voice_activity.h"

namespace pet::audio {

void PetVoiceActivity::start(uint32_t now_ms)
{
    active_ = true;
    in_turn_ = false;
    session_started_ms_ = now_ms;
    last_voice_ms_ = now_ms;
    turn_started_ms_ = now_ms;
}

void PetVoiceActivity::stop()
{
    active_ = false;
    in_turn_ = false;
}

PetVoiceActivity::Event PetVoiceActivity::update(uint32_t now_ms, uint16_t mean_absolute)
{
    return updateSpeech(now_ms, mean_absolute >= kVoiceMeanAbsolute);
}

PetVoiceActivity::Event PetVoiceActivity::updateSpeech(uint32_t now_ms, bool speech)
{
    if (!active_) return Event::None;
    // Check the deadline before considering new audio: a packet arriving
    // after expiry must not silently extend a finished session.
    if (static_cast<uint32_t>(now_ms - session_started_ms_) >= kSessionMaximumMs ||
        static_cast<uint32_t>(now_ms - last_voice_ms_) >= kSessionInactivityMs) {
        stop();
        return Event::SessionExpired;
    }
    if (speech) last_voice_ms_ = now_ms;
    if (!in_turn_ && speech) {
        in_turn_ = true;
        turn_started_ms_ = now_ms;
        return Event::TurnStarted;
    }
    if (in_turn_ && (static_cast<uint32_t>(now_ms - last_voice_ms_) >= kSilenceToEndTurnMs ||
                     static_cast<uint32_t>(now_ms - turn_started_ms_) >= kMaxTurnMs)) {
        in_turn_ = false;
        return Event::TurnEnded;
    }
    return Event::None;
}

}  // namespace pet::audio
