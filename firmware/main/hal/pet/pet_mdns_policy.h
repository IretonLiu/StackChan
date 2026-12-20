#pragma once

#include <cstddef>
#include <cstdint>

namespace pet::hardware {
// IPv4 values are in canonical host order (a.b.c.d -> 0xAABBCCDD).
// Discovered addresses and advertised ports are routing hints, never identity.
constexpr bool validDiscoveryCandidate(uint32_t candidate, uint32_t local, uint32_t mask,
                                       uint16_t port, uint16_t configured_port)
{
    const uint8_t first = static_cast<uint8_t>(candidate >> 24);
    const uint8_t second = static_cast<uint8_t>(candidate >> 16);
    const bool private_address = first == 10 || (first == 172 && second >= 16 && second <= 31) ||
                                 (first == 192 && second == 168);
    const uint32_t host = candidate & ~mask;
    const uint32_t host_mask = ~mask;
    return private_address && mask != 0 && host_mask >= 3 && (host_mask & (host_mask + 1)) == 0 &&
           port != 0 && port == configured_port &&
           (candidate & mask) == (local & mask) && host != 0 && host != ~mask && candidate != local;
}

// A bounded, deduplicated candidate list. Rotate the first attempt across
// retries so one untrusted advertisement cannot permanently pin selection.
class DiscoveryCandidates {
public:
    static constexpr size_t kMax = 4;
    void add(uint32_t candidate) {
        for (size_t i = 0; i < count_; ++i) if (items_[i] == candidate) return;
        if (count_ < kMax) items_[count_++] = candidate;
    }
    size_t size() const { return count_; }
    uint32_t select(uint32_t attempt) const { return count_ ? items_[attempt % count_] : 0; }
private:
    uint32_t items_[kMax]{};
    size_t count_ = 0;
};

// A stable certificate identity is independently configured. No IP literal,
// wildcard, trailing dot, whitespace or discovery-supplied identity is valid.
inline bool validDiscoveryTlsName(const char* name)
{
    if (name == nullptr) return false;
    size_t length = 0, label = 0;
    bool has_dot = false, has_letter = false;
    char previous = '\0';
    for (; name[length] != '\0'; ++length) {
        if (length >= 253) return false;
        const char c = name[length];
        if (c == '.') {
            if (label == 0 || previous == '-') return false;
            has_dot = true; label = 0;
        } else {
            if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-')) return false;
            if (label == 0 && c == '-') return false;
            if (++label > 63) return false;
            if (c >= 'a' && c <= 'z') has_letter = true;
        }
        previous = c;
    }
    return has_dot && has_letter && label > 0 && previous != '-';
}
}  // namespace pet::hardware
