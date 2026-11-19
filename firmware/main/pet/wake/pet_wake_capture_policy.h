/* SPDX-License-Identifier: MIT */
#pragma once

#include <algorithm>
#include <cstddef>
#include <cstdint>
#include <cstring>

namespace pet::wake {

// Adapt the activation threshold to quiet-room background levels while
// bounding it so soft speech has a lower threshold than the old fixed 900.
// This is still an energy gate, not a speech classifier.
class WakeCaptureGate {
public:
    void reset() { noise_floor_ = 120; }
    [[nodiscard]] bool update(uint16_t level)
    {
        const uint32_t threshold = std::clamp<uint32_t>(noise_floor_ * 2u + 100u, 300u, 900u);
        const bool active = level >= threshold;
        if (!active) noise_floor_ = (noise_floor_ * 31u + level) / 32u;
        return active;
    }
private:
    uint32_t noise_floor_ = 120;
};

class WakeReadFaultTracker {
public:
    static constexpr unsigned kFailureLimit = 5;
    void reset() { failures_ = 0; }
    [[nodiscard]] bool failure() { return ++failures_ >= kFailureLimit; }
    [[nodiscard]] bool firstFailure() const { return failures_ == 1; }
private:
    unsigned failures_ = 0;
};

// Fixed-capacity ring over caller-owned storage. It records raw interleaved
// blocks without allocating in the capture loop, and replays oldest first.
class WakePreroll {
public:
    static constexpr size_t kBlocks = 20;  // 200 ms at 10 ms per block

    [[nodiscard]] bool initialize(int16_t* storage, size_t samples_per_block)
    {
        if (storage == nullptr || samples_per_block == 0) return false;
        storage_ = storage;
        samples_per_block_ = samples_per_block;
        clear();
        return true;
    }
    void clear() { next_ = count_ = 0; }
    [[nodiscard]] bool push(const int16_t* samples, size_t count)
    {
        if (storage_ == nullptr || samples == nullptr || count != samples_per_block_) return false;
        std::memcpy(storage_ + next_ * samples_per_block_, samples, count * sizeof(int16_t));
        next_ = (next_ + 1) % kBlocks;
        if (count_ < kBlocks) ++count_;
        return true;
    }
    template <typename Feed>
    [[nodiscard]] bool replay(Feed&& feed) const
    {
        if (storage_ == nullptr) return false;
        const size_t first = (next_ + kBlocks - count_) % kBlocks;
        for (size_t i = 0; i < count_; ++i) {
            const size_t index = (first + i) % kBlocks;
            if (!feed(storage_ + index * samples_per_block_, samples_per_block_)) return false;
        }
        return true;
    }
private:
    int16_t* storage_ = nullptr;
    size_t samples_per_block_ = 0;
    size_t next_ = 0;
    size_t count_ = 0;
};

}  // namespace pet::wake
