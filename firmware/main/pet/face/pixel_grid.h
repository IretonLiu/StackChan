/* SPDX-License-Identifier: MIT */
#pragma once

#include <algorithm>
#include <array>
#include <cstdint>

namespace pet::face {

// A fixed screen-space grid. The one-pixel horizontal margins centre the
// 318x240 image on the 320x240 panel without non-integer scaling.
struct PixelGrid {
    static constexpr int kScale = 6;
    static constexpr int kWidth = 53;
    static constexpr int kHeight = 40;
    static constexpr int kScreenWidth = 320;
    static constexpr int kScreenHeight = 240;
    static constexpr int kOffsetX = 1;
    static constexpr int kOffsetY = 0;
    static constexpr int kCount = kWidth * kHeight;

    static constexpr float designX(int x) { return (static_cast<float>(x) + .5f) * 320.0f / kWidth; }
    static constexpr float designY(int y) { return (static_cast<float>(y) + .5f) * 240.0f / kHeight; }
    static constexpr int screenX(int x) { return kOffsetX + x * kScale; }
    static constexpr int screenY(int y) { return kOffsetY + y * kScale; }
    // Same sample-centre comparison used by rasterization, without a
    // reciprocal-rounding discrepancy at exact path boundaries.
    static int firstSampleAtOrAfter(float design_x)
    {
        int low=0, high=kWidth;
        while (low<high) {
            const int mid=low+(high-low)/2;
            if (designX(mid)<design_x) low=mid+1;
            else high=mid;
        }
        return low;
    }
};

struct PixelGridDirty {
    int left = PixelGrid::kWidth;
    int top = PixelGrid::kHeight;
    int right = -1;
    int bottom = -1;
    bool empty() const { return right < left || bottom < top; }
    void include(int x, int y)
    {
        left = std::min(left, x); top = std::min(top, y);
        right = std::max(right, x); bottom = std::max(bottom, y);
    }
};

inline PixelGridDirty pixelGridDifference(const uint16_t* current, const uint16_t* previous, bool valid)
{
    PixelGridDirty dirty;
    if (!valid) {
        dirty.include(0, 0);
        dirty.include(PixelGrid::kWidth - 1, PixelGrid::kHeight - 1);
        return dirty;
    }
    for (int y = 0; y < PixelGrid::kHeight; ++y) {
        for (int x = 0; x < PixelGrid::kWidth; ++x) {
            const int i = y * PixelGrid::kWidth + x;
            if (current[i] != previous[i]) dirty.include(x, y);
        }
    }
    return dirty;
}

} // namespace pet::face
