/* SPDX-License-Identifier: MIT */
#pragma once

#include <cstddef>
#include <cstdint>

namespace pet::audio {

constexpr size_t kSpeechChunkSamples = 480;  // 20 ms at 24 kHz.
constexpr size_t kSpeechPrefillSamples = kSpeechChunkSamples * 10;  // 200 ms.

constexpr bool validSpeechChunk(uint32_t total, uint32_t received, size_t samples)
{
    return total > 0 && received < total && samples > 0 && samples <= kSpeechChunkSamples &&
           samples <= total - received &&
           (samples == kSpeechChunkSamples || received + samples == total);
}

constexpr bool speechPrefillReady(size_t buffered, uint32_t received, uint32_t total)
{
    return buffered == kSpeechPrefillSamples || (buffered > 0 && received == total);
}

}  // namespace pet::audio
