/* SPDX-License-Identifier: MIT */
#include <pet/behaviour/water_animation.h>
#include <cassert>
using pet::behaviour::WaterAnimation;
int main()
{
    WaterAnimation a;
    assert(WaterAnimation::mayStart(true,false,false,false,true));
    assert(!WaterAnimation::mayStart(false,false,false,false,true));
    assert(!WaterAnimation::mayStart(true,true,false,false,true));
    assert(!WaterAnimation::mayStart(true,false,true,false,true));
    assert(!WaterAnimation::mayStart(true,false,false,true,true));
    assert(!WaterAnimation::mayStart(true,false,false,false,false));
    assert(!a.sample(0).active);
    assert(a.start(100)); assert(!a.start(101));
    assert(a.sample(100).active && a.sample(100).morph==0);
    const auto halfway=a.sample(550); assert(halfway.morph>=125 && halfway.morph<=130);
    assert(a.sample(1000).morph==255);
    assert(a.sample(2400).shake_degrees==0);
    auto returning=a.sample(2900); assert(returning.active && returning.morph<255 && returning.morph>0);
    assert(!a.sample(3350).active && !a.active());
    assert(a.start(0));
    bool moved_eyes=false, shook=false;
    for (uint32_t t=WaterAnimation::kShakeStartMs;t<WaterAnimation::kShakeEndMs;t+=20) {
        auto f=a.sample(t); moved_eyes |= f.eye_offset!=0; shook |= f.shake_degrees!=0;
        assert(f.eye_offset>=-1 && f.eye_offset<=1 && f.shake_degrees>=-5 && f.shake_degrees<=5);
    }
    assert(moved_eyes && shook);a.cancel();
    assert(a.start(0xffffff00u));
    assert(a.sample(0xffffff00u+1000u).active);
    a.cancel(); assert(!a.active() && !a.sample(0).active);
}
