/* SPDX-License-Identifier: MIT */
#include <pet/face/pixel_face_rasterizer.h>
#include <cassert>
using namespace pet::face;
static FacePath rect(float x0,float y0,float x1,float y1,Color c,const char* id)
{
    FacePath p{};p.node_id=id;p.style.color=c;p.style.fill=true;p.command_count=5;
    p.commands[0].type=PathCommandType::Move;p.commands[0].first={x0,y0};
    p.commands[1].type=PathCommandType::Line;p.commands[1].first={x1,y0};
    p.commands[2].type=PathCommandType::Line;p.commands[2].first={x1,y1};
    p.commands[3].type=PathCommandType::Line;p.commands[3].first={x0,y1};
    p.commands[4].type=PathCommandType::Close;return p;
}
int main()
{
    FaceDrawing d{};d.background={248,245,237};d.path_count=5;
    d.paths[0]=rect(75,90,245,190,{7,16,24},"face-root");
    d.paths[1]=rect(85,100,145,178,{248,245,237},"left-eye");
    d.paths[2]=rect(175,100,235,178,{248,245,237},"right-eye");
    d.paths[3]=rect(110,128,140,164,{7,16,24},"left-pupil");
    d.paths[4]=rect(180,128,210,164,{7,16,24},"right-pupil");
    PixelFaceRasterizer r;PixelFaceRasterizer::Frame original{},frame{};
    assert(r.render(d,original));
    d.water_animation_active=true;d.water_morph=0;
    assert(r.render(d,frame));assert(original==frame); // no transition jump
    d.water_morph=255;assert(r.render(d,frame));
    assert(frame[30*PixelGrid::kWidth+26]==packRgb565({63,150,196}));
    assert(frame[4*PixelGrid::kWidth+26]==packRgb565({49,128,175}));
    const auto still=frame;
    d.water_eye_offset=1;assert(r.render(d,frame));
    assert(!pixelGridDifference(still.data(),frame.data(),true).empty());
    d.water_eye_offset=0;d.water_shake_degrees=5;assert(r.render(d,frame));
    assert(!pixelGridDifference(still.data(),frame.data(),true).empty());
    d.water_animation_active=false;d.water_morph=0;d.water_shake_degrees=0;d.water_eye_offset=0;
    assert(r.render(d,frame));assert(original==frame); // cleanup/interruption
}
