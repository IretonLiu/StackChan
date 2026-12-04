/* SPDX-License-Identifier: MIT */
// Offline host preview of the actual compiled animation and pixel renderer.
#include <pet/behaviour/water_animation.h>
#include <pet/face/pixel_face_rasterizer.h>
#include <pet/preset/face_animation_engine.h>
#include <pet/preset/face_preset_registry.h>
#include <pet/preset/face_preset_renderer.h>
#include <cstdio>
#include <filesystem>
#include <fstream>

int main(int argc,char** argv)
{
    if (argc!=2) return 2;
    std::filesystem::create_directories(argv[1]);
    const auto* preset=pet::preset::defaultFacePreset();
    pet::preset::FacePresetEvaluation evaluation{};
    pet::preset::FaceAnimationRuntime runtime{};
    if (!preset || !pet::preset::evaluateFacePreset(*preset,0,evaluation) ||
        !pet::preset::initializeFaceAnimation(*preset,evaluation,runtime)) return 1;
    // Settle the idle pose before starting the manual demonstration.
    for(int i=0;i<50;++i) {
        if(!pet::preset::evaluateFacePreset(*preset,0,evaluation) ||
           !pet::preset::advanceFaceAnimation(*preset,.02f,evaluation,runtime)) return 1;
    }
    pet::behaviour::WaterAnimation timeline;
    if(!timeline.start(0)) return 1;
    pet::face::PixelFaceRasterizer raster;
    pet::face::PixelFaceRasterizer::Frame pixels{};
    for(uint32_t ms=0;ms<=5000;ms+=50) {
        pet::face::FaceDrawing drawing{};
        if(!pet::preset::evaluateFacePreset(*preset,0,evaluation) ||
           !pet::preset::advanceFaceAnimation(*preset,.05f,evaluation,runtime) ||
           !pet::preset::buildFaceDrawing(evaluation,drawing)) return 1;
        const auto f=timeline.sample(ms);
        drawing.water_animation_active=f.active;
        drawing.water_morph=f.morph;
        drawing.water_shake_degrees=f.shake_degrees;
        drawing.water_eye_offset=f.eye_offset;
        if(!raster.render(drawing,pixels)) return 1;
        char filename[32];std::snprintf(filename,sizeof(filename),"frame-%03u.ppm",unsigned(ms/50));
        std::ofstream out(std::filesystem::path(argv[1])/filename,std::ios::binary);
        out << "P6\n" << pet::face::PixelGrid::kWidth << ' ' << pet::face::PixelGrid::kHeight << "\n255\n";
        for(auto value:pixels) {const auto c=pet::face::unpackRgb565(value); const char rgb[]={char(c.red),char(c.green),char(c.blue)};out.write(rgb,3);}
        if(!out) return 1;
    }
}
