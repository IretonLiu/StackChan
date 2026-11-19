/* SPDX-License-Identifier: MIT */
#pragma once

#include <cstdint>

namespace pet::hardware {

// First retry after 1 s, doubling to a 30 s cap. Attempts continue until the
// station gets an IP address; association is never attempted in a tight loop.
[[nodiscard]] inline constexpr uint32_t wifiRetryDelayMs(uint32_t attempt)
{
    return attempt >= 5 ? 30000u : (1000u << attempt);
}

}  // namespace pet::hardware
