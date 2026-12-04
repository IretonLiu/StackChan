/* SPDX-License-Identifier: MIT */
#pragma once

#include <algorithm>
#include <cmath>
#include <cstdint>

namespace pet::behaviour {

struct WaterAnimationFrame {
    bool active = false;
    uint8_t morph = 0;       // 0 = current pet, 255 = bottle
    int8_t shake_degrees = 0;
    int8_t eye_offset = 0;   // shared gaze offset, in logical grid cells
};

/** One-shot, local-only visual study. Clock is supplied by the caller; no
 * scheduler, audio, network traffic, servo command or storage is involved. */
class WaterAnimation {
public:
    static constexpr uint32_t kMorphMs=900;
    static constexpr uint32_t kShakeStartMs=1100;
    static constexpr uint32_t kShakeEndMs=2200;
    static constexpr uint32_t kReturnStartMs=2350;
    static constexpr uint32_t kDurationMs=3250;

    static bool mayStart(bool awake,bool server_expression,bool speech_session,bool pending_session,bool idle_goal)
    {
        return awake && !server_expression && !speech_session && !pending_session && idle_goal;
    }
    bool start(uint32_t now)
    {
        if (active_) return false;
        active_=true; started_=now; return true;
    }
    void cancel() { active_=false; }
    bool active() const { return active_; }
    WaterAnimationFrame sample(uint32_t now)
    {
        if (!active_) return {};
        const uint32_t elapsed=now-started_; // wrap-safe for bounded duration
        if (elapsed>=kDurationMs) { active_=false; return {}; }
        float morph=1.0f;
        if (elapsed<kMorphMs) morph=smooth(float(elapsed)/kMorphMs);
        else if (elapsed>=kReturnStartMs) morph=1.0f-smooth(float(elapsed-kReturnStartMs)/kMorphMs);
        float shake=0.0f, gaze=0.0f;
        if (elapsed>=kShakeStartMs && elapsed<kShakeEndMs) {
            const float since=float(elapsed-kShakeStartMs)*.001f;
            const float remaining=float(kShakeEndMs-elapsed)*.001f;
            const float envelope=std::min(1.0f,std::min(since/.18f,remaining/.18f));
            shake=5.0f*std::max(0.0f,envelope)*std::sin(since*21.9911486f);
            gaze=std::max(0.0f,envelope)*std::sin(since*9.42477796f);
        }
        return {true,static_cast<uint8_t>(std::lround(morph*255.0f)),
                static_cast<int8_t>(std::lround(shake)),static_cast<int8_t>(std::lround(gaze))};
    }
private:
    static float smooth(float t) { t=std::clamp(t,0.0f,1.0f); return t*t*(3.0f-2.0f*t); }
    uint32_t started_=0;
    bool active_=false;
};

} // namespace pet::behaviour
