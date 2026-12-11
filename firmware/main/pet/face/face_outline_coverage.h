/* SPDX-License-Identifier: MIT */
#pragma once

#include "face_pixel_compositor.h"

#include <algorithm>
#include <cstdint>

namespace pet::face {

// Edge contributions plus a difference array for fully covered interiors.
// This avoids walking the entire opaque span for every subrow.
inline void accumulateOutlineSpan(uint8_t* edge, int16_t* delta, int32_t clip_first, int32_t clip_last,
                                  int16_t first_q4, int16_t end_q4)
{
    if (first_q4 >= end_q4) return;
    const int32_t first = std::max<int32_t>(clip_first, first_q4 / 16);
    const int32_t last = std::min<int32_t>(clip_last, (end_q4 - 1) / 16);
    if (first > last) return;
    edge[first] += scanlineCoverageQ4(first_q4, end_q4, first);
    if (first == last) return;
    edge[last] += scanlineCoverageQ4(first_q4, end_q4, last);
    if (first + 1 < last) {
        delta[first + 1] += 16;
        delta[last] -= 16;
    }
}

inline uint8_t resolveOutlineCoverage(uint8_t accumulated)
{
    // Four subrows, each with 0..16 horizontal coverage; round to Q4.
    return static_cast<uint8_t>((accumulated + 2) / 4);
}

}  // namespace pet::face
