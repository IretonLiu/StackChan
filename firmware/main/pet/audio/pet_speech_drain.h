#pragma once

#include <array>
#include <cstddef>
#include <cstdint>

namespace pet::audio {
// CoreS3's TX path uses a bounded ring of 16-bit DMA frames. Once more than
// one entire ring of silence has been accepted by its blocking writer, every
// descriptor containing earlier speech must have completed. The extra descriptor
// covers a partially filled current DMA buffer. This is tied to the board's
// current 16-bit, at-most-stereo I2S configuration and must be hardware tested.
// Silence is local padding; it is not included in the protocol sample count.
template <size_t DmaDescriptors, size_t DmaFrames, size_t MaxSlots, typename Writer>
bool drainSpeechDma(Writer&& writer)
{
    static_assert(DmaDescriptors > 0 && DmaDescriptors <= 32);
    static_assert(DmaFrames > 0 && DmaFrames <= 1024);
    static_assert(MaxSlots > 0 && MaxSlots <= 2);
    constexpr size_t kPaddingSamples = (DmaDescriptors + 1) * DmaFrames * MaxSlots;
    constexpr size_t kWriteSamples = 480;
    const std::array<int16_t, kWriteSamples> silence{};
    for (size_t offset = 0; offset < kPaddingSamples; offset += kWriteSamples) {
        const size_t remaining = kPaddingSamples - offset;
        if (!writer(silence.data(), remaining < kWriteSamples ? remaining : kWriteSamples)) return false;
    }
    return true;
}
}  // namespace pet::audio
