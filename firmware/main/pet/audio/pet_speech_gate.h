/* SPDX-License-Identifier: MIT */
#pragma once

#include <atomic>
#include <cstdint>

namespace pet::audio {

// Cross-task ownership handshake. Only the network task starts/finishes a
// speech response; the app task grants output after wake input and local audio
// have actually stopped. Resuming retains the reservation until capture opens.
enum class SpeechGateState : uint8_t { Idle, Requested, Ready, Playing, Resuming };

class PetSpeechGate {
public:
    [[nodiscard]] SpeechGateState state() const { return _state.load(std::memory_order_acquire); }
    [[nodiscard]] bool busy() const { return state() != SpeechGateState::Idle; }
    bool request() { return transition(SpeechGateState::Idle, SpeechGateState::Requested); }
    bool ready() { return transition(SpeechGateState::Requested, SpeechGateState::Ready); }
    bool beginPlayback() { return transition(SpeechGateState::Ready, SpeechGateState::Playing); }
    bool resumeCapture() { return transition(SpeechGateState::Playing, SpeechGateState::Resuming); }
    void release() { _state.store(SpeechGateState::Idle, std::memory_order_release); }

private:
    bool transition(SpeechGateState from, SpeechGateState to)
    {
        return _state.compare_exchange_strong(from, to, std::memory_order_acq_rel);
    }
    std::atomic<SpeechGateState> _state{SpeechGateState::Idle};
};

inline PetSpeechGate petSpeechGate;

}  // namespace pet::audio
