/* SPDX-License-Identifier: MIT */
// Linked against the compiled face presets by the firmware build, or as a
// standalone host test with the build's generated header include directory.
#include <pet/face/pixel_face_rasterizer.h>
#include <pet/preset/face_animation_engine.h>
#include <pet/preset/face_preset_registry.h>
#include <pet/preset/face_preset_renderer.h>
#include <cstdio>
#include <string_view>

int main()
{
    const auto* preset=pet::preset::defaultFacePreset();
    if (!preset) return 1;
    int rendered=0;
    for (uint8_t goal=0;goal<preset->animation_goal_count;++goal) {
        pet::preset::FacePresetEvaluation evaluation{};
        pet::preset::FaceAnimationRuntime runtime{};
        if (!pet::preset::evaluateFacePreset(*preset,0,evaluation) ||
            !pet::preset::initializeFaceAnimation(*preset,evaluation,runtime)) return 2;
        for (int i=0;i<50;++i) {
            if (!pet::preset::evaluateFacePreset(*preset,0,evaluation) ||
                !pet::preset::advanceFaceAnimation(*preset,.02f,evaluation,runtime)) return 3;
        }
        const auto* name=preset->animation_goals[goal].id;
        if (!pet::preset::dispatchFaceAnimationGoal(*preset,name,evaluation,runtime,true)) {
            std::fprintf(stderr,"Could not activate goal %s\n",name);return 4;
        }
        pet::face::PixelFaceRasterizer raster;
        pet::face::PixelFaceRasterizer::Frame pixels{};
        for (int i=0;i<150;++i) {
            pet::face::FaceDrawing drawing{};
            if (!pet::preset::evaluateFacePreset(*preset,0,evaluation) ||
                !pet::preset::advanceFaceAnimation(*preset,.02f,evaluation,runtime) ||
                !pet::preset::buildFaceDrawing(evaluation,drawing)) return 5;
            drawing.pixel_widen_happy_eyes = std::string_view(name)=="happy";
            if (!raster.render(drawing,pixels)) {
                std::fprintf(stderr,"Pixel render failed for %s at frame %d\n",name,i);return 5;
            }
            ++rendered;
        }
    }
    std::printf("Pixel rasterized %d frames across %u compiled animation goals.\n",rendered,unsigned(preset->animation_goal_count));
}
