/*
 * SPDX-License-Identifier: MIT
 */
#pragma once

#include "face.h"

#include <algorithm>
#include <cmath>
#include <cstdint>

namespace pet::face {

inline uint16_t packRgb565(Color color)
{
    return static_cast<uint16_t>(((uint16_t(color.red) & 0xf8u) << 8u) | ((uint16_t(color.green) & 0xfcu) << 3u) |
                                 (uint16_t(color.blue) >> 3u));
}

inline Color unpackRgb565(uint16_t value)
{
    return {static_cast<uint8_t>(((value >> 11u) & 0x1fu) * 255u / 31u),
            static_cast<uint8_t>(((value >> 5u) & 0x3fu) * 255u / 63u),
            static_cast<uint8_t>((value & 0x1fu) * 255u / 31u)};
}

inline uint16_t sourceOverRgb565(Color source, float opacity, uint16_t destination)
{
    const uint8_t alpha = static_cast<uint8_t>(std::lround(std::clamp(opacity, 0.0f, 1.0f) * 255.0f));
    if (alpha == 0) return destination;
    if (alpha == 255) return packRgb565(source);
    const Color behind = unpackRgb565(destination);
    const Color result{
        static_cast<uint8_t>((uint16_t(source.red) * alpha + uint16_t(behind.red) * (255u - alpha) + 127u) / 255u),
        static_cast<uint8_t>((uint16_t(source.green) * alpha + uint16_t(behind.green) * (255u - alpha) + 127u) /
                             255u),
        static_cast<uint8_t>((uint16_t(source.blue) * alpha + uint16_t(behind.blue) * (255u - alpha) + 127u) / 255u)};
    return packRgb565(result);
}

// Horizontal scanline endpoints use 1/16-pixel units. This covers only the
// two edge pixels; fully covered interior pixels remain opaque overwrites.
inline uint8_t scanlineCoverageQ4(int16_t first_q4, int16_t end_q4, int32_t x)
{
    const int32_t left = std::max<int32_t>(first_q4, x * 16);
    const int32_t right = std::min<int32_t>(end_q4, (x + 1) * 16);
    return static_cast<uint8_t>(std::clamp<int32_t>(right - left, 0, 16));
}

/**
 * Apply a face-shell occluder after binary shell coverage has accepted it.
 * Fully opaque lids overwrite eye pixels; authored fractional opacity is used
 * only for intentional fades such as the waking eyelid animation.
 */
inline uint16_t compositeMaskedOccluderRgb565(Color face_color, float opacity, uint16_t destination)
{
    return sourceOverRgb565(face_color, opacity, destination);
}

inline uint16_t compositeMaskedCoverageRgb565(Color face_color, uint16_t packed_face, float opacity,
                                              uint8_t path_coverage, uint8_t shell_coverage, uint16_t destination)
{
    const uint8_t edge = std::min(path_coverage, shell_coverage);
    if (edge == 0) return destination;
    if (edge == 16 && opacity >= 1.0f) return packed_face;
    return compositeMaskedOccluderRgb565(face_color, edge == 16 ? opacity : opacity * edge / 16.0f, destination);
}

}  // namespace pet::face
