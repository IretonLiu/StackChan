#include <pet/face/face_pixel_compositor.h>

#include <cassert>
#include <initializer_list>

int main()
{
    using namespace pet::face;

    // A scanline span from x=1.5 to x=4.25 has two fractional edge pixels.
    assert(scanlineCoverageQ4(24, 68, 0) == 0);
    assert(scanlineCoverageQ4(24, 68, 1) == 8);
    assert(scanlineCoverageQ4(24, 68, 2) == 16);
    assert(scanlineCoverageQ4(24, 68, 3) == 16);
    assert(scanlineCoverageQ4(24, 68, 4) == 4);
    assert(scanlineCoverageQ4(24, 68, 5) == 0);
    // A very narrow span within one pixel must not get two paints.
    assert(scanlineCoverageQ4(35, 41, 2) == 6);

    const Color eye{248, 245, 237};
    const Color shell{7, 16, 24};
    const uint16_t eye_pixel = packRgb565(eye);

    // An exactly transparent waking lid must leave the eye unchanged.
    assert(compositeMaskedOccluderRgb565(shell, 0.0f, eye_pixel) == eye_pixel);
    // An ordinary eyelid remains a true overwrite.
    assert(compositeMaskedOccluderRgb565(shell, 1.0f, eye_pixel) == packRgb565(shell));
    // A partially faded eyelid must neither disappear nor remain fully shut.
    const uint16_t faded = compositeMaskedOccluderRgb565(shell, 0.5f, eye_pixel);
    assert(faded != eye_pixel);
    assert(faded != packRgb565(shell));

    // Optimized opaque interiors must be identical to the original coverage
    // composition, including partial edges and authored waking fades.
    for (uint8_t path = 0; path <= 16; ++path) {
        for (uint8_t mask = 0; mask <= 16; ++mask) {
            for (float opacity : {0.0f, 0.25f, 0.5f, 0.999f, 1.0f}) {
                const uint8_t edge = std::min(path, mask);
                const uint16_t expected = compositeMaskedOccluderRgb565(
                    shell, edge == 16 ? opacity : opacity * edge / 16.0f, eye_pixel);
                assert(compositeMaskedCoverageRgb565(shell, packRgb565(shell), opacity, path, mask, eye_pixel) == expected);
            }
        }
    }
    return 0;
}
