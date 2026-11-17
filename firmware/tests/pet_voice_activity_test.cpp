#include <pet/audio/pet_voice_activity.h>

#include <cassert>
#include <cstdint>
#include <limits>

using pet::audio::PetVoiceActivity;

int main()
{
    using Event = PetVoiceActivity::Event;
    PetVoiceActivity activity;
    assert(activity.update(0, 1000) == Event::None);
    activity.start(100);
    assert(activity.update(200, 0) == Event::None);
    assert(activity.update(300, 900) == Event::TurnStarted);
    assert(activity.update(1000, 1000) == Event::None);
    assert(activity.update(1999, 0) == Event::None);
    assert(activity.update(2000, 0) == Event::TurnEnded);
    assert(activity.update(60999, 0) == Event::None);
    assert(activity.update(61000, 1000) == Event::SessionExpired);
    assert(!activity.listening());

    const uint32_t start = std::numeric_limits<uint32_t>::max() - 2000;
    activity.start(start);
    assert(activity.update(start + 100, 1000) == Event::TurnStarted);
    assert(activity.update(start + 1100, 0) == Event::TurnEnded);
    assert(activity.update(start + 60100, 0) == Event::SessionExpired);

    activity.start(0);
    assert(activity.update(1, 1000) == Event::TurnStarted);
    assert(activity.update(20001, 1000) == Event::TurnEnded);
    activity.stop();
    assert(!activity.inTurn());

    // False VAD positives cannot keep the microphone active indefinitely.
    activity.start(0);
    for (uint32_t now = 1000; now < PetVoiceActivity::kSessionMaximumMs; now += 1000) {
        assert(activity.updateSpeech(now, true) != Event::SessionExpired);
    }
    assert(activity.updateSpeech(PetVoiceActivity::kSessionMaximumMs, true) == Event::SessionExpired);
    return 0;
}
