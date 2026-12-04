/* SPDX-License-Identifier: MIT */
#include <pet/face/water_bottle_morph.h>
#include <cassert>
using namespace pet::face;
int main()
{
    WaterBottleMorph morph;
    WaterBottleMorph::Mask source{},output{};
    for(int y=12;y<30;++y) for(int x=14;x<38;++x) source[y*PixelGrid::kWidth+x]=1;
    morph.begin(source);morph.sample(0,output);assert(output==source);
    morph.sample(255,output);
    for(int i=0;i<PixelGrid::kCount;++i)
        assert(output[i]==((kWaterBottleMask[static_cast<std::size_t>(i)/8]>>(i%8))&1u));
    morph.sample(128,output);
    int count=0;for(auto cell:output) count+=cell;
    assert(count>0 && count<PixelGrid::kCount);
    // A new invocation captures its own current silhouette, not a stale face.
    source.fill(0);source[20*PixelGrid::kWidth+26]=1;
    morph.begin(source);morph.sample(0,output);assert(output==source);
}
