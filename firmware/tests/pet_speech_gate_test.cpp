#include <pet/audio/pet_speech_gate.h>
#include <pet/audio/pet_speech_buffer_policy.h>
#include <cassert>

int main()
{
    using namespace pet::audio;
    PetSpeechGate gate;
    assert(!gate.busy());
    assert(!gate.beginPlayback());
    assert(gate.request());
    assert(!gate.request());
    assert(gate.busy());
    assert(!gate.beginPlayback());
    assert(gate.ready());
    assert(gate.beginPlayback());
    assert(gate.resumeCapture());
    assert(gate.state() == SpeechGateState::Resuming);
    gate.release();
    assert(!gate.busy());
    assert(gate.request());
    gate.release();  // a disconnect or failed handoff must not leave it stuck
    assert(!gate.busy());

    // Full frames fill 200 ms; a short final response must also flush.
    assert(validSpeechChunk(6000, 0, 480));
    assert(!validSpeechChunk(6000, 0, 100));
    assert(!validSpeechChunk(6000, 0, 481));
    assert(!speechPrefillReady(4320, 4320, 6000));
    assert(speechPrefillReady(4800, 4800, 6000));
    assert(validSpeechChunk(700, 480, 220));
    assert(speechPrefillReady(700, 700, 700));
    assert(!validSpeechChunk(700, 700, 1));
}
