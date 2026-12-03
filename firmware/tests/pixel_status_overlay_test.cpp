/* SPDX-License-Identifier: MIT */
#include <pet/face/pixel_status_overlay.h>
#include <cassert>
using namespace pet::face;
int main()
{
    PixelStatusOverlay layer;
    assert(layer.update({PixelWifiStatus::Unknown,-1}));
    assert(layer.indexAt(45,2)==PixelStatusOverlay::Muted);
    assert(layer.indexAt(46,3)==PixelStatusOverlay::Transparent); // unknown, not full
    assert(!layer.update({PixelWifiStatus::Unknown,-1}));
    assert(layer.update({PixelWifiStatus::Connected,75}));
    assert(layer.indexAt(6,2)==PixelStatusOverlay::WifiBlue);
    assert(layer.indexAt(46,3)==PixelStatusOverlay::BatteryGreen);
    assert(layer.indexAt(47,3)==PixelStatusOverlay::BatteryGreen);
    assert(layer.indexAt(48,3)==PixelStatusOverlay::Transparent);
    assert(layer.update({PixelWifiStatus::Disconnected,15}));
    PixelGridDirty unchanged_face;
    assert(unchanged_face.empty());
    PixelStatusOverlay::includeDirty(unchanged_face);
    assert(unchanged_face.left==3 && unchanged_face.top==1 && unchanged_face.right==50 && unchanged_face.bottom==7);
    for (int n=0;n<7;++n) assert(layer.indexAt(3+n,1+n)==PixelStatusOverlay::Alert);
    assert(layer.indexAt(46,3)==PixelStatusOverlay::BatteryAmber);
    assert(layer.indexAt(47,3)==PixelStatusOverlay::Transparent);
    assert(layer.indexAt(30,20)==PixelStatusOverlay::Transparent);
    assert(layer.update({PixelWifiStatus::Connected,1000}));
    assert(layer.indexAt(48,3)==PixelStatusOverlay::BatteryGreen);
    assert(!layer.update({PixelWifiStatus::Connected,100})); // clamped before comparison
}
