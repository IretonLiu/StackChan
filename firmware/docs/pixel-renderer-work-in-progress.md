# Pixel renderer work in progress

This is an experimental worktree, not a completed release. The original smooth
renderer remains the default; `CONFIG_PET_PIXEL_FACE=y` enables the prototype.
A combined renderer/status build from the dependent status worktree was flashed
to the connected device for evaluation. The original build remains available
for rollback; do not share either binary because local credentials are embedded.

## Implemented

- A fixed 53x40 logical grid, allocation-free point-sampled Bézier scanlines,
  normal painter ordering, shell-clipped occluders and authored opacity. Stable
  authored node IDs drive procedural, grid-aware eyes, pupils and whiskers;
  unknown nodes retain generic rendering. No path-array indexes or patched
  animation frames are used.
- A separate optional LVGL presentation path with reusable small frame buffers,
  dirty-cell comparison and nearest-neighbor expansion. Grid lines are drawn
  during expansion rather than as a separate full-screen image filter.
- Host tests for grid mapping, dirty bounds, filled geometry, semantic features,
  single-opacity compositing and shell clipping; the full 23-test host suite
  passed. A separate host run rendered 1,200 frames across all eight compiled
  animation goals. An isolated ESP-IDF build with the pixel option enabled also
  passed. This build embeds local development credentials:
  never publish its binaries, sdkconfig or logs.
- `tests/pixel_face_preview.cpp` exercises the actual compiled default face,
  advancing the animation runtime before rendering. The scratch preview must be
  linked with the compiled preset header and relevant shape/animation sources.

## Release blockers

- On 2026-12-03 the user confirmed the physical screen looked right and a brief
  wake-phrase interaction worked. Continue checking non-idle expressions and
  longer conversations; the host preview is not a display capture.
- Eyelid coverage uses pose-driven mask coverage, not preview timestamps, but
  must be verified across all expressions, rapid transitions and opacity fades.
- Hardware logs showed WakeNet ready and Wi-Fi connected. In short windows the
  combined build reported ~14.5–16.7 ms mean render time and 35–47 LVGL renders
  per 5 s on active samples. A prior smooth sample reported ~33.7 ms and 26
  renders per 5 s, but workloads were uncontrolled; these counts are renderer
  invocations, not measured panel FPS. Stress, visual and audio handoff testing
  remain open.
- Verify one-pixel grid, partial updates, first frame, non-default backgrounds,
  allocation fallback and sleep/wake on device. The UI status implementation
  lives in the dependent status worktree; it uses a validity-aware battery read.

The worktree includes a copy of the pre-existing uncommitted firmware baseline.
Do not commit or merge the baseline as if it were part of this feature; review
and separate the changes first. Do not expose ignored local configs or artifacts.
