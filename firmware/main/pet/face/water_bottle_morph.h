/* SPDX-License-Identifier: MIT */
#pragma once

#include "pixel_grid.h"
#include "water_bottle_mask.generated.h"

#include <algorithm>
#include <array>
#include <cstdint>

namespace pet::face {

/** A fixed-grid silhouette morph. The target is a 265-byte authored bitmask;
 * signed chamfer distances are computed once per animation for the captured
 * source, and once per renderer for the static target. No full-screen image
 * filter or distance-field computation runs per animation frame. */
class WaterBottleMorph {
public:
    using Mask=std::array<uint8_t,PixelGrid::kCount>;
    void begin(const Mask& source)
    {
        if (!target_ready_) {
            for (int i=0;i<PixelGrid::kCount;++i)
                mask_[i]=(kWaterBottleMask[static_cast<std::size_t>(i)/8] >> (i%8)) & 1u;
            distances(mask_,target_);
            target_ready_=true;
        }
        distances(source,source_);
    }
    void sample(uint8_t amount,Mask& out) const
    {
        for(int i=0;i<PixelGrid::kCount;++i) {
            const int value=int(source_[i])*(255-int(amount))+int(target_[i])*int(amount);
            out[i]=value<=0 ? 1 : 0;
        }
    }
private:
    using Field=std::array<int8_t,PixelGrid::kCount>;
    static constexpr uint8_t kMax=126;
    Field source_{},target_{};
    Mask mask_{},work_{};
    bool target_ready_=false;

    void distanceTo(const Mask& mask,bool foreground)
    {
        for(int i=0;i<PixelGrid::kCount;++i) work_[i]=(bool(mask[i])==foreground) ? 0 : kMax;
        auto relax=[&](int x,int y,int nx,int ny,int cost) {
            if(nx<0 || nx>=PixelGrid::kWidth || ny<0 || ny>=PixelGrid::kHeight) return;
            const int i=y*PixelGrid::kWidth+x,n=ny*PixelGrid::kWidth+nx;
            work_[i]=static_cast<uint8_t>(std::min<int>(work_[i],std::min<int>(kMax,work_[n]+cost)));
        };
        for(int y=0;y<PixelGrid::kHeight;++y) for(int x=0;x<PixelGrid::kWidth;++x) {
            relax(x,y,x-1,y,3);relax(x,y,x,y-1,3);relax(x,y,x-1,y-1,4);relax(x,y,x+1,y-1,4);
        }
        for(int y=PixelGrid::kHeight-1;y>=0;--y) for(int x=PixelGrid::kWidth-1;x>=0;--x) {
            relax(x,y,x+1,y,3);relax(x,y,x,y+1,3);relax(x,y,x+1,y+1,4);relax(x,y,x-1,y+1,4);
        }
    }
    void distances(const Mask& mask,Field& result)
    {
        distanceTo(mask,true);
        for(int i=0;i<PixelGrid::kCount;++i) result[i]=static_cast<int8_t>(work_[i]);
        distanceTo(mask,false);
        for(int i=0;i<PixelGrid::kCount;++i) if(mask[i]) result[i]=-static_cast<int8_t>(work_[i]);
    }
};

} // namespace pet::face
