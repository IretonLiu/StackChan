/*
 * SPDX-License-Identifier: MIT
 */
#pragma once

#include "glyph_paths.h"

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
 * Binary software face rasterizer presented through an LVGL canvas.
 *
 * LVGL owns display lifecycle and DMA presentation only. Opaque authored
 * paths are scan-converted directly into the persistent RGB565 framebuffer with
 * overwrite semantics, so overlapping face parts never receive SRC_OVER
 * vector blending. Masked eyelids are a binary intersection with the face
 * shell coverage and likewise overwrite the underlying eye.
 */
class LvglFaceRenderer {
public:
    explicit LvglFaceRenderer(lv_obj_t* parent);
    ~LvglFaceRenderer();

    LvglFaceRenderer(const LvglFaceRenderer&)            = delete;
    LvglFaceRenderer& operator=(const LvglFaceRenderer&) = delete;

    void render(const FacePose& pose);
    void render(const FaceDrawing& drawing);
    [[nodiscard]] LvglFaceRenderStageMetrics lastStageMetrics() const
    {
        return last_stage_metrics_;
    }

private:
    void clearArea(const lv_area_t& area, Color color);
    void clearCoverageArea(const lv_area_t& area);

    lv_obj_t* canvas_               = nullptr;
    lv_draw_buf_t* draw_buffer_     = nullptr;
    // One byte per pixel is used as a binary face-shell coverage bit.
    lv_draw_buf_t* coverage_buffer_ = nullptr;
    Color drawing_background_{};
    FaceDrawing previous_drawing_{};
    bool previous_drawing_valid_ = false;
    LvglFaceRenderStageMetrics last_stage_metrics_{};
};

}  // namespace pet::face
