#pragma once

#include <cstddef>
#include <cstdint>

namespace pet::audio {
// Experimental speech_stream_v1 limits. These checks are not sufficient for
// playback on their own: readiness, audio ownership, timeouts and cleanup must
// still be enforced by the wire session before the capability is advertised.
constexpr uint32_t kSpeechStreamMaxSamples = 24000 * 12;
constexpr size_t kSpeechStreamChunkSamples = 480;

constexpr bool validSpeechStreamLimit(uint32_t maximum)
{
    return maximum > 0 && maximum <= kSpeechStreamMaxSamples;
}

constexpr bool validSpeechStreamChunk(uint32_t maximum, uint32_t received,
                                      size_t count, bool tail_received)
{
    return validSpeechStreamLimit(maximum) && received <= maximum &&
           !tail_received && count > 0 && count <= kSpeechStreamChunkSamples &&
           count <= maximum - received;
}

constexpr bool validSpeechStreamEnd(uint32_t maximum, uint32_t received, uint32_t declared)
{
    return validSpeechStreamLimit(maximum) && received > 0 &&
           received <= maximum && declared == received;
}
}  // namespace pet::audio
