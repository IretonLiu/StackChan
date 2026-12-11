/*
 * SPDX-License-Identifier: MIT
 */
#pragma once

#include "glyph_paths.h"
#include "pixel_status_overlay.h"

#include <lvgl.h>

#include <cstdint>

namespace pet::face {

struct LvglFaceRenderStageMetrics {
    uint32_t clear_us    = 0;
    uint32_t ink_us      = 0;
    uint32_t coverage_us = 0;
    uint32_t occluder_us = 0;
};

/**
 * Software scanline face rasterizer presented through an LVGL canvas.
 *
 * Fully covered opaque pixels overwrite. Outer silhouette paths use four
 * vertical coverage samples; interior paths retain horizontal edge coverage.
 * Eyelids remain clipped to the face shell.
 */
class LvglFaceRenderer {
public:
    explicit LvglFaceRenderer(lv_obj_t* parent);
    ~LvglFaceRenderer();

    LvglFaceRenderer(const LvglFaceRenderer&)            = delete;
    LvglFaceRenderer& operator=(const LvglFaceRenderer&) = delete;

    void render(const FacePose& pose);
    void render(const FaceDrawing& drawing);
    [[nodiscard]] bool pixelStatusEnabled() const;
    void updatePixelStatus(PixelStatus status);
    [[nodiscard]] LvglFaceRenderStageMetrics lastStageMetrics() const
    {
        return last_stage_metrics_;
    }

private:
    struct PixelState;
    void renderPixel(const FaceDrawing& drawing);
    void presentPixel();
    PixelState* pixel_state_ = nullptr;
    void clearArea(const lv_area_t& area, Color color);
    void clearCoverageArea(const lv_area_t& area);

    bool owns_outline_caches_       = false;
    lv_obj_t* canvas_               = nullptr;
    lv_draw_buf_t* draw_buffer_     = nullptr;
    // One byte per pixel stores 0..16 face-shell coverage.
    lv_draw_buf_t* coverage_buffer_ = nullptr;
    Color drawing_background_{};
    FaceDrawing previous_drawing_{};
    bool previous_drawing_valid_ = false;
    LvglFaceRenderStageMetrics last_stage_metrics_{};
};

}  // namespace pet::face
