# Pixel status overlay work in progress

This worktree is separate from, and depends on, the experimental pixel renderer;
it also contains a copy of the existing uncommitted firmware baseline. A combined
experimental build was flashed to the connected device for evaluation. It is
not a finished release.

`pixel_status_overlay.h` models the approved fixed screen-space Wi-Fi and
battery indicators independently of face animation, with a small indexed-color
layer and explicit unknown, disconnected, low and normal states. It returns
whether the status has changed so the presenter can invalidate both status
regions even when the face is static. The presenter composites status during
pixel expansion and polls a cached battery/Wi-Fi snapshot once per second. A
validity-aware `PetHardware::batteryLevel` avoids the legacy 100% fallback.
The host test checks colors, layout, disconnected slash, clamping, dirty regions
and unknown battery handling; the 24-test host suite passed.

Still required:

- On 2026-12-03 the user confirmed Kiwi's screen looked right and a brief wake
  interaction worked. Still verify truthful live values, disconnect/reconnect,
  battery reading availability, charge-level changes and status-only repaint
  while the face is idle.
- Verify the recording indication, existing sleep policy, grid alignment, face
  overlap behavior, audio, wake-word responsiveness and local touch handling.
- Measure status-update and display costs under load. Host tests cover the dirty
  bounds policy; a complete LVGL/device integration test is still needed.
Never commit ignored local credentials, firmware binaries or unrelated baseline
changes with this feature.
