/* SPDX-License-Identifier: MIT */
#include <pet/face/pixel_face_rasterizer.h>
#include <pet/preset/face_preset_registry.h>
#include <pet/preset/face_preset_renderer.h>
#include <pet/preset/face_animation_engine.h>
#include <fstream>
#include <iostream>

int main(int argc, char** argv)
{
    if (argc < 2 || argc > 4) return 2;
    const float seconds=argc>=3 ? std::stof(argv[2]) : 1.0f;
    const char* goal=argc==4 ? argv[3] : nullptr;
    if (seconds<0.0f || seconds>60.0f) return 2;
    const auto* preset=pet::preset::defaultFacePreset();
    pet::face::FaceDrawing drawing{};
    pet::preset::FacePresetEvaluation evaluation{};
    pet::preset::FaceAnimationRuntime runtime{};
    if (!preset || !pet::preset::evaluateFacePreset(*preset,0,evaluation) ||
        !pet::preset::initializeFaceAnimation(*preset,evaluation,runtime)) return 1;
    if (goal && !pet::preset::dispatchFaceAnimationGoal(*preset,goal,evaluation,runtime,true)) return 1;
    for (float t=0;t<seconds;) {
        const float dt=std::min(0.02f,seconds-t);
        if (dt<=0 || !pet::preset::evaluateFacePreset(*preset,0,evaluation) ||
            !pet::preset::advanceFaceAnimation(*preset,dt,evaluation,runtime)) return 1;
        t+=dt;
    }
    if (!pet::preset::buildFaceDrawing(evaluation,drawing)) return 1;
    drawing.pixel_widen_happy_eyes = goal != nullptr && std::string_view(goal) == "happy";
    pet::face::PixelFaceRasterizer raster;
    pet::face::PixelFaceRasterizer::Frame pixels{};
    if (!raster.render(drawing,pixels)) return 1;
    std::ofstream out(argv[1],std::ios::binary);
    out << "P6\n" << pet::face::PixelGrid::kWidth << ' ' << pet::face::PixelGrid::kHeight << "\n255\n";
    for (auto px:pixels) {
        auto color=pet::face::unpackRgb565(px);
        const char rgb[]={char(color.red),char(color.green),char(color.blue)};
        out.write(rgb,3);
    }
    return out ? 0 : 1;
}
