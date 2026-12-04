/* SPDX-License-Identifier: MIT */
#include <pet/face/pixel_face_rasterizer.h>
#include <cassert>
#include <cstdint>

using namespace pet::face;

static FacePath rect(float x1, float y1, float x2, float y2, Color c, bool mask=false)
{
    FacePath p{};
    p.style.color=c; p.style.fill=true; p.masked_occluder=mask;
    p.command_count=5;
    p.commands[0].type=PathCommandType::Move; p.commands[0].first={x1,y1};
    p.commands[1].type=PathCommandType::Line; p.commands[1].first={x2,y1};
    p.commands[2].type=PathCommandType::Line; p.commands[2].first={x2,y2};
    p.commands[3].type=PathCommandType::Line; p.commands[3].first={x1,y2};
    p.commands[4].type=PathCommandType::Close;
    return p;
}

int main()
{
    static_assert(PixelGrid::screenX(0)==1 && PixelGrid::screenX(53)==319);
    static_assert(PixelGrid::screenY(40)==240);
    for (int i=0;i<PixelGrid::kWidth;++i) {
        const float centre=PixelGrid::designX(i);
        assert(PixelGrid::firstSampleAtOrAfter(centre)==i);
        assert(PixelGrid::firstSampleAtOrAfter(std::nextafter(centre,INFINITY))==i+1);
    }
    assert(PixelGrid::firstSampleAtOrAfter(-100)==0);
    assert(PixelGrid::firstSampleAtOrAfter(400)==PixelGrid::kWidth);
    FaceDrawing d{}; d.background={255,255,255}; d.path_count=3;
    d.paths[0]=rect(60,60,260,200,{0,0,0});
    d.paths[1]=rect(90,80,140,160,{255,255,255});
    d.paths[2]=rect(0,70,320,110,{0,0,0},true); d.paths[2].layer=10;
    PixelFaceRasterizer raster; PixelFaceRasterizer::Frame a{}, b{};
    assert(raster.render(d,a));
    const auto pixel=[&](int x,int y){return a[y*PixelGrid::kWidth+x];};
    assert(pixel(0,15)==packRgb565({255,255,255})); // lid clipped to shell
    assert(pixel(17,15)==packRgb565({0,0,0}));     // lid covers eye
    assert(pixel(17,22)==packRgb565({255,255,255})); // eye below lid
    b=a; assert(pixelGridDifference(a.data(),b.data(),true).empty());
    b[2*PixelGrid::kWidth+4] ^= 1;
    const auto dirty=pixelGridDifference(a.data(),b.data(),true);
    assert(dirty.left==4 && dirty.right==4 && dirty.top==2 && dirty.bottom==2);
    assert(!pixelGridDifference(a.data(),b.data(),false).empty());
    // Semantic eye nodes use identical oval geometry on the fixed grid;
    // pupil placement is derived from the animated source geometry.
    FaceDrawing e{}; e.background={255,255,255}; e.path_count=5;
    e.paths[0]=rect(30,30,290,220,{0,0,0});
    e.paths[1]=rect(86,100,146,178,{255,255,255}); e.paths[1].node_id="left-eye";
    e.paths[2]=rect(174,100,234,178,{255,255,255}); e.paths[2].node_id="right-eye";
    e.paths[3]=rect(110,128,140,164,{0,0,0}); e.paths[3].node_id="left-pupil";
    e.paths[4]=rect(180,128,210,164,{0,0,0}); e.paths[4].node_id="right-pupil";
    assert(raster.render(e,a));
    // Both eye silhouettes use the same oval; gaze may be off-centre.
    const auto white=packRgb565({255,255,255});
    assert(a[17*PixelGrid::kWidth+14]!=white); // oval corner
    assert(a[19*PixelGrid::kWidth+15]==white); // curved edge
    assert(a[19*PixelGrid::kWidth+37]==white);
    // A fractional lid must not be blended twice when coverage is expanded.
    FaceDrawing fade{}; fade.background={255,255,255}; fade.path_count=3;
    fade.paths[0]=rect(30,30,290,220,{0,0,0});
    fade.paths[1]=rect(86,100,146,178,{255,255,255}); fade.paths[1].node_id="left-eye";
    fade.paths[2]=rect(80,90,150,190,{0,0,0},true); fade.paths[2].layer=10; fade.paths[2].style.opacity=.5f;
    assert(raster.render(fade,b));
    assert(b[23*PixelGrid::kWidth+18]==sourceOverRgb565({0,0,0},.5f,white));
    // Thin authored whiskers are visible on the grid even when their vector
    // height is smaller than a logical pixel.
    FaceDrawing whisker{}; whisker.background={255,255,255}; whisker.path_count=2;
    whisker.paths[0]=rect(90,60,240,200,{0,0,0});
    whisker.paths[1]=rect(30,150,70,151,{0,0,0}); whisker.paths[1].node_id="left-upper-whisker";
    assert(raster.render(whisker,b));
    bool found=false; for(int y=20;y<30;++y) for(int x=3;x<12;++x) found |= b[y*PixelGrid::kWidth+x]!=white;
    assert(found);
    // Happy's sub-grid eyelid gap gets one extra logical row, without
    // modifying the authored path or widening other animation goals.
    FaceDrawing happy{}; happy.background={255,255,255}; happy.path_count=5;
    happy.paths[0]=rect(30,30,290,220,{0,0,0});
    happy.paths[1]=rect(86,100,146,178,{255,255,255}); happy.paths[1].node_id="left-eye";
    happy.paths[2]=rect(174,100,234,178,{255,255,255}); happy.paths[2].node_id="right-eye";
    happy.paths[3]=rect(60,144,150,200,{0,0,0},true);
    happy.paths[3].node_id="left-lower-eyelid-mask"; happy.paths[3].layer=10;
    happy.paths[4]=rect(170,144,260,200,{0,0,0},true);
    happy.paths[4].node_id="right-lower-eyelid-mask"; happy.paths[4].layer=10;
    assert(raster.render(happy,a));
    happy.pixel_widen_happy_eyes=true;
    assert(raster.render(happy,b));
    assert(a[24*PixelGrid::kWidth+16]==packRgb565({0,0,0}));
    assert(b[24*PixelGrid::kWidth+16]==white);
    assert(a[24*PixelGrid::kWidth+36]==packRgb565({0,0,0}));
    assert(b[24*PixelGrid::kWidth+36]==white);
    happy.pixel_widen_happy_eyes=false;
    assert(raster.render(happy,b));
    assert(pixelGridDifference(a.data(),b.data(),true).empty());
    // Motion remains procedural and changes the resulting grid image.
    assert(raster.render(e,a));
    for(auto& command:e.paths[3].commands) if(command.type==PathCommandType::Move || command.type==PathCommandType::Line) command.first.x-=6;
    assert(raster.render(e,b));
    assert(!pixelGridDifference(a.data(),b.data(),true).empty());
    d.path_count=0; assert(!raster.render(d,a));
}
