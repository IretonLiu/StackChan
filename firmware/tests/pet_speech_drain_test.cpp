#include "pet/audio/pet_speech_drain.h"
#include "pet/audio/pet_speech_completion.h"
#include <cassert>
#include <cstddef>
#include <cstdint>
#include <string>

int main()
{
    size_t samples = 0, calls = 0;
    const bool completed = pet::audio::drainSpeechDma<6, 240, 2>(
        [&](const int16_t* data, size_t count) {
            ++calls;
            assert(count > 0 && count <= 480);
            for (size_t i = 0; i < count; ++i) assert(data[i] == 0);
            samples += count;
            return true;
        });
    assert(completed);
    assert(samples == 7 * 240 * 2);
    assert(calls == 7);

    calls = 0;
    const bool failed = pet::audio::drainSpeechDma<6, 240, 2>(
        [&](const int16_t*, size_t) { return ++calls < 3; });
    assert(!failed);
    assert(calls == 3);

    samples = 0;
    assert((pet::audio::drainSpeechDma<2, 10, 1>(
        [&](const int16_t*, size_t count) { samples += count; return true; })));
    assert(samples == 30);

    for (int failure = 0; failure < 5; ++failure) {
        std::string order;
        const auto step = [&](char id, int number) {
            order += id;
            return failure != number;
        };
        const bool ok = pet::audio::completeSpeechPlayback(
            [&] { return step('d', 1); }, [&] { return step('c', 2); },
            [&] { return step('r', 3); }, [&] { return step('a', 4); });
        if (failure == 0) { assert(ok); assert(order == "dcra"); }
        if (failure == 1) { assert(!ok); assert(order == "d"); }
        if (failure == 2) { assert(!ok); assert(order == "dc"); }
        if (failure == 3) { assert(!ok); assert(order == "dcr"); }
        if (failure == 4) { assert(!ok); assert(order == "dcra"); }
    }
    return 0;
}
