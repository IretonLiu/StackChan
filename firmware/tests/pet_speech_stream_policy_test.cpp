#include "pet/audio/pet_speech_stream_policy.h"
#include <cassert>
#include <cstdint>
#include <limits>

using namespace pet::audio;

int main()
{
    assert(!validSpeechStreamLimit(0));
    assert(validSpeechStreamLimit(kSpeechStreamMaxSamples));
    assert(!validSpeechStreamLimit(kSpeechStreamMaxSamples + 1));
    assert(validSpeechStreamChunk(960, 0, 480, false));
    assert(validSpeechStreamChunk(960, 480, 480, false));
    assert(validSpeechStreamChunk(960, 480, 120, false));
    assert(!validSpeechStreamChunk(960, 600, 1, true));
    assert(!validSpeechStreamChunk(960, 480, 481, false));
    assert(!validSpeechStreamChunk(960, 960, 1, false));
    assert(!validSpeechStreamChunk(960, 961, 1, false));
    assert(!validSpeechStreamChunk(960, 0, 0, false));
    assert(!validSpeechStreamChunk(kSpeechStreamMaxSamples,
                                   std::numeric_limits<uint32_t>::max(), 1, false));
    assert(validSpeechStreamEnd(960, 600, 600));
    assert(!validSpeechStreamEnd(960, 0, 0));
    assert(!validSpeechStreamEnd(960, 600, 599));
    assert(!validSpeechStreamEnd(960, 961, 961));
    return 0;
}
