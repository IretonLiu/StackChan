#pragma once
#include <cstddef>
#include <cstdint>

namespace pet::hardware {
// Collect a bounded candidate from local mDNS. Returns false on failure; no
// static-host fallback or trust decision is made here. `address` is IPv4 text.
[[nodiscard]] bool discoverPhoneEndpoint(char* address, size_t size, uint16_t expected_port);
}
