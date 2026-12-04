/* SPDX-License-Identifier: MIT */
#pragma once

#include "face_pixel_compositor.h"
#include "pixel_grid.h"

#include <algorithm>
#include <array>
#include <cstdint>

namespace pet::face {

// This is screen-space state, not an animation-engine node. Unknown is a
// first-class state: a failed battery read must never be shown as 100%.
enum class PixelWifiStatus : uint8_t { Unknown, Connected, Disconnected };
struct PixelStatus {
    PixelWifiStatus wifi = PixelWifiStatus::Unknown;
    int battery_percent = -1; // -1 means unavailable; otherwise 0..100
};

/** Small, independent overlay. Each cell is a palette index (zero means
 * transparent). Changes can be composited during the presenter's existing
 * expansion pass; the face animation never modifies this layer. */
class PixelStatusOverlay {
public:
    enum : uint8_t { Transparent, WifiBlue, BatteryGreen, BatteryAmber, Muted, Alert };
    static constexpr int kWifiX=3, kWifiY=1, kWifiW=7, kWifiH=7;
    static constexpr int kBatteryX=44, kBatteryY=2, kBatteryW=6, kBatteryH=4;

    bool update(PixelStatus status)
    {
        status.battery_percent = status.battery_percent < 0 ? -1 : std::min(status.battery_percent,100);
        if (valid_ && status.wifi == previous_.wifi && status.battery_percent == previous_.battery_percent) return false;
        wifi_.fill(Transparent); battery_.fill(Transparent);
        const uint8_t wc=status.wifi == PixelWifiStatus::Connected ? WifiBlue : Muted;
        const uint8_t bc=status.battery_percent < 0 ? Muted : (status.battery_percent <= 20 ? BatteryAmber : BatteryGreen);
        // Stepped 5x5 Wi-Fi glyph, positioned in the upper-left screen corner.
        setWifi(5,2,wc); setWifi(6,2,wc); setWifi(7,2,wc);
        setWifi(4,3,wc); setWifi(8,3,wc);
        setWifi(5,4,wc); setWifi(6,4,wc); setWifi(7,4,wc);
        setWifi(6,6,wc);
        if (status.wifi == PixelWifiStatus::Disconnected) {
            for (int n=0;n<7;++n) setWifi(3+n,1+n,Alert);
        }
        // Upper-right 5x4 outline with a centred two-cell terminal. The body
        // and terminal mirror top-to-bottom across the icon's x axis, and the
        // icon right edge leaves the same three-cell margin as Wi-Fi's left.
        for (int x=44;x<=48;++x) { setBattery(x,2,bc); setBattery(x,5,bc); }
        for (int y=3;y<=4;++y) { setBattery(44,y,bc); setBattery(48,y,bc); setBattery(49,y,bc); }
        const int level = status.battery_percent <= 0 ? 0 : std::max(1,(status.battery_percent*3+50)/100);
        for (int x=45;x<45+level;++x) for (int y=3;y<=4;++y) setBattery(x,y,bc);
        previous_=status; valid_=true;
        return true;
    }

    // Called only when status changes; includes both old and new indicator
    // extents even when the underlying face frame did not change.
    static void includeDirty(PixelGridDirty& dirty)
    {
        dirty.include(kWifiX,kWifiY);
        dirty.include(kWifiX+kWifiW-1,kWifiY+kWifiH-1);
        dirty.include(kBatteryX,kBatteryY);
        dirty.include(kBatteryX+kBatteryW-1,kBatteryY+kBatteryH-1);
    }

    uint8_t indexAt(int x,int y) const
    {
        if (x>=kWifiX && x<kWifiX+kWifiW && y>=kWifiY && y<kWifiY+kWifiH)
            return wifi_[(y-kWifiY)*kWifiW+x-kWifiX];
        if (x>=kBatteryX && x<kBatteryX+kBatteryW && y>=kBatteryY && y<kBatteryY+kBatteryH)
            return battery_[(y-kBatteryY)*kBatteryW+x-kBatteryX];
        return Transparent;
    }
    static uint16_t rgb565(uint8_t index)
    {
        switch (index) {
        case WifiBlue: return packRgb565({45,125,190});
        case BatteryGreen: return packRgb565({55,145,85});
        case BatteryAmber: return packRgb565({220,135,35});
        case Muted: return packRgb565({165,170,165});
        case Alert: return packRgb565({205,55,55});
        default: return 0;
        }
    }
private:
    void setWifi(int x,int y,uint8_t c) { wifi_[(y-kWifiY)*kWifiW+x-kWifiX]=c; }
    void setBattery(int x,int y,uint8_t c) { battery_[(y-kBatteryY)*kBatteryW+x-kBatteryX]=c; }
    std::array<uint8_t,kWifiW*kWifiH> wifi_{};
    std::array<uint8_t,kBatteryW*kBatteryH> battery_{};
    PixelStatus previous_{};
    bool valid_=false;
};

} // namespace pet::face
