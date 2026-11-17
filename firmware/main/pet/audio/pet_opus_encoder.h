/* SPDX-License-Identifier: MIT */
#pragma once

#include <array>
#include <cstddef>
#include <cstdint>

namespace pet::audio {

/** One 60 ms, 16 kHz mono frame per packet; no per-frame allocation by this
 * wrapper. The ESP codec itself allocates its encoder state at open().
 */
class PetOpusEncoder {
public:
    static constexpr size_t kSamplesPerFrame = 960;
    static constexpr size_t kMaxPacketBytes = 4096;
    using Samples = std::array<int16_t, kSamplesPerFrame>;
    using Packet = std::array<uint8_t, kMaxPacketBytes>;

    ~PetOpusEncoder();
    PetOpusEncoder() = default;
    PetOpusEncoder(const PetOpusEncoder&) = delete;
    PetOpusEncoder& operator=(const PetOpusEncoder&) = delete;

    [[nodiscard]] bool open();
    void close();
    [[nodiscard]] bool encode(Samples& samples, Packet& packet, size_t& packet_size);

private:
    void* encoder_ = nullptr;
};

}  // namespace pet::audio
