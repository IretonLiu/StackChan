/*
 * SPDX-License-Identifier: MIT
 */
#pragma once

#include "glyph_paths.h"

#include <lvgl.h>

namespace pet::face {

struct LvglFaceRenderStageMetrics {
    uint32_t clear_us    = 0;
    uint32_t ink_us      = 0;
    uint32_t coverage_us = 0;
    uint32_t occluder_us = 0;
};

/**
 * Pet Base adapter for the shared, smooth face path model.
 *
 * The canvas is a persistent ARGB8888 buffer in PSRAM. Each frame repaints only
 * the union of the previous and current ink bounds, so the cost scales with the
 * face area instead of the whole screen.
 *
 * The LVGL/ThorVG vector pipeline is stack hungry: render() needs roughly 21 KiB
 * of stack, so it must not run on the default 8 KiB main task. Pet Base raises
 * CONFIG_ESP_MAIN_TASK_STACK_SIZE for exactly this reason.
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
    static lv_color_t toLvColor(Color color);

#if LV_USE_VECTOR_GRAPHIC
    void clearArea(const lv_area_t& area, Color color);
    void clearMaskArea(const lv_area_t& area);
    void clearOccluderArea(const lv_area_t& area);
    void drawInk(const FaceDrawing& drawing, const lv_area_t& area, bool mask_only, int16_t path_layer = 0);
    void drawMaskedOccluders(const FaceDrawing& drawing, const lv_area_t& area, int16_t layer);
    static void submitPath(lv_draw_vector_dsc_t* descriptor, const FacePath& path, bool mask_only);
#endif

    lv_obj_t* canvas_                    = nullptr;
    lv_obj_t* mask_canvas_               = nullptr;
    lv_obj_t* occluder_canvas_           = nullptr;
    lv_draw_buf_t* draw_buffer_          = nullptr;
    lv_draw_buf_t* mask_draw_buffer_     = nullptr;
    lv_draw_buf_t* occluder_draw_buffer_ = nullptr;
    Color drawing_background_{};
    FaceDrawing previous_drawing_{};
    bool previous_drawing_valid_ = false;
    LvglFaceRenderStageMetrics last_stage_metrics_{};
};

}  // namespace pet::face
