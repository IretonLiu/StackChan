#include <pet/face/face_pixel_compositor.h>

#include <cassert>

int main()
{
    using namespace pet::face;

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
    return 0;
}
