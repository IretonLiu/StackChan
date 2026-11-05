/*
 * SPDX-License-Identifier: MIT
 */
#include "lvgl_face_renderer.h"

#include "glyph_paths.h"

#include <esp_timer.h>

#include <algorithm>
#include <cmath>
#include <cstring>

namespace pet::face {
namespace {

#if LV_USE_VECTOR_GRAPHIC

constexpr int32_t kCanvasWidth  = static_cast<int32_t>(kDesignWidth);
constexpr int32_t kCanvasHeight = static_cast<int32_t>(kDesignHeight);

lv_opa_t toOpacity(float value)
{
    return static_cast<lv_opa_t>(std::lround(std::clamp(value, 0.0f, 1.0f) * static_cast<float>(LV_OPA_COVER)));
}

lv_fpoint_t point(Vec2 value)
{
    return {value.x, value.y};
}

void configure(lv_draw_vector_dsc_t* descriptor, const PathStyle& style)
{
    lv_draw_vector_dsc_set_fill_opa(descriptor,
                                    style.fill ? toOpacity(style.opacity) : static_cast<lv_opa_t>(LV_OPA_TRANSP));
    lv_draw_vector_dsc_set_stroke_opa(descriptor,
                                      style.stroke ? toOpacity(style.opacity) : static_cast<lv_opa_t>(LV_OPA_TRANSP));
    if (style.fill) {
        lv_draw_vector_dsc_set_fill_color(descriptor,
                                          lv_color_make(style.color.red, style.color.green, style.color.blue));
    }
    if (style.stroke) {
        lv_draw_vector_dsc_set_stroke_color(descriptor,
                                            lv_color_make(style.color.red, style.color.green, style.color.blue));
        lv_draw_vector_dsc_set_stroke_width(descriptor, style.stroke_width);
        lv_draw_vector_dsc_set_stroke_cap(descriptor, LV_VECTOR_STROKE_CAP_ROUND);
        lv_draw_vector_dsc_set_stroke_join(descriptor, LV_VECTOR_STROKE_JOIN_ROUND);
    }
}

/// Bounding box of every control point, grown by the widest stroke half-width.
///
/// The control hull always contains the curve, so this box is a safe dirty
/// region even for animated (already transformed) path geometry.
bool bounds(const FaceDrawing& drawing, lv_area_t& area)
{
    float low_x    = 0.0f;
    float low_y    = 0.0f;
    float high_x   = 0.0f;
    float high_y   = 0.0f;
    float margin   = 0.0f;
    bool any_point = false;

    for (uint8_t path_index = 0; path_index < drawing.path_count; ++path_index) {
        const FacePath& path = drawing.paths[path_index];
        // Masked occluders can intentionally extend above the face. Their
        // visible coverage is bounded by the ordinary face mask, already
        // represented by the remaining paths.
        if (path.masked_occluder) continue;
        margin = std::max(margin, (path.style.stroke ? path.style.stroke_width * 0.5f : 0.0f) + 2.0f);
        for (uint8_t index = 0; index < path.command_count; ++index) {
            const PathCommand& command = path.commands[index];
            // Only the control points that belong to this command define the
            // hull; unused fields are zero-initialised.
            const Vec2 points[3] = {command.first, command.second, command.end};
            const uint8_t count =
                command.type == PathCommandType::Cubic
                    ? 3
                    : ((command.type == PathCommandType::Move || command.type == PathCommandType::Line) ? 1 : 0);
            for (uint8_t point_index = 0; point_index < count; ++point_index) {
                const Vec2& value = points[point_index];
                if (!any_point) {
                    low_x     = value.x;
                    low_y     = value.y;
                    high_x    = value.x;
                    high_y    = value.y;
                    any_point = true;
                } else {
                    low_x  = std::min(low_x, value.x);
                    low_y  = std::min(low_y, value.y);
                    high_x = std::max(high_x, value.x);
                    high_y = std::max(high_y, value.y);
                }
            }
        }
    }

    if (!any_point) {
        return false;
    }

    area.x1 = std::max<int32_t>(0, static_cast<int32_t>(std::floor(low_x - margin)));
    area.y1 = std::max<int32_t>(0, static_cast<int32_t>(std::floor(low_y - margin)));
    area.x2 = std::min<int32_t>(kCanvasWidth - 1, static_cast<int32_t>(std::ceil(high_x + margin)));
    area.y2 = std::min<int32_t>(kCanvasHeight - 1, static_cast<int32_t>(std::ceil(high_y + margin)));
    return area.x1 <= area.x2 && area.y1 <= area.y2;
}

void unite(lv_area_t& target, const lv_area_t& other)
{
    target.x1 = std::min(target.x1, other.x1);
    target.y1 = std::min(target.y1, other.y1);
    target.x2 = std::max(target.x2, other.x2);
    target.y2 = std::max(target.y2, other.y2);
}

void expand(lv_area_t& area)
{
    area.x1 = std::max<int32_t>(0, area.x1 - 1);
    area.y1 = std::max<int32_t>(0, area.y1 - 1);
    area.x2 = std::min<int32_t>(kCanvasWidth - 1, area.x2 + 1);
    area.y2 = std::min<int32_t>(kCanvasHeight - 1, area.y2 + 1);
}

#endif

}  // namespace

LvglFaceRenderer::LvglFaceRenderer(lv_obj_t* parent)
{
    canvas_ = lv_canvas_create(parent);
    lv_obj_set_size(canvas_, static_cast<lv_coord_t>(kDesignWidth), static_cast<lv_coord_t>(kDesignHeight));
    lv_obj_align(canvas_, LV_ALIGN_CENTER, 0, 0);
    lv_obj_remove_flag(canvas_, LV_OBJ_FLAG_SCROLLABLE);
    // The canvas is the frontmost face object. Bubble its click event to the
    // full-screen panel, whose LVGL callback only records a generic ScreenTap.
    lv_obj_add_flag(canvas_, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_flag(canvas_, LV_OBJ_FLAG_EVENT_BUBBLE);

#if LV_USE_VECTOR_GRAPHIC
    // An ARGB8888 canvas lets the vector engine rasterize straight into the
    // persistent buffer, so a frame never allocates a temporary surface. The
    // 300 KiB buffer lives in PSRAM on the Pet Base board.
    draw_buffer_ = lv_draw_buf_create(static_cast<uint32_t>(kDesignWidth), static_cast<uint32_t>(kDesignHeight),
                                      LV_COLOR_FORMAT_ARGB8888, LV_STRIDE_AUTO);
    lv_canvas_set_draw_buf(canvas_, draw_buffer_);

    // A persistent transparent coverage buffer records every ordinary face
    // path. Eyelids are then drawn through it, so their large moving rectangles
    // can never paint beyond the rendered face.
    mask_canvas_ = lv_canvas_create(parent);
    lv_obj_set_size(mask_canvas_, static_cast<lv_coord_t>(kDesignWidth), static_cast<lv_coord_t>(kDesignHeight));
    lv_obj_add_flag(mask_canvas_, LV_OBJ_FLAG_HIDDEN);
    mask_draw_buffer_ = lv_draw_buf_create(static_cast<uint32_t>(kDesignWidth), static_cast<uint32_t>(kDesignHeight),
                                           LV_COLOR_FORMAT_ARGB8888, LV_STRIDE_AUTO);
    lv_canvas_set_draw_buf(mask_canvas_, mask_draw_buffer_);

    clearArea({0, 0, kCanvasWidth - 1, kCanvasHeight - 1}, drawing_background_);
    clearMaskArea({0, 0, kCanvasWidth - 1, kCanvasHeight - 1});
    lv_obj_invalidate(canvas_);
#endif
}

LvglFaceRenderer::~LvglFaceRenderer()
{
#if LV_USE_VECTOR_GRAPHIC
    if (mask_draw_buffer_) {
        lv_draw_buf_destroy(mask_draw_buffer_);
    }
    if (draw_buffer_) {
        lv_draw_buf_destroy(draw_buffer_);
    }
#endif
    if (mask_canvas_) {
        lv_obj_delete(mask_canvas_);
    }
    if (canvas_) {
        lv_obj_delete(canvas_);
    }
}

void LvglFaceRenderer::render(const FacePose& pose)
{
    render(buildFaceDrawing(pose));
}

void LvglFaceRenderer::render(const FaceDrawing& drawing)
{
#if LV_USE_VECTOR_GRAPHIC
    last_stage_metrics_ = {};
    lv_area_t ink_area{};
    const bool has_ink = drawing.path_count > 0 && bounds(drawing, ink_area);

    // Repainting only the ink region keeps the PSRAM write traffic low enough
    // for 30 fps; a full 320 x 240 canvas clear alone costs about 20 ms.
    lv_area_t dirty{};
    bool has_dirty                = false;
    const bool background_changed = drawing.background.red != drawing_background_.red ||
                                    drawing.background.green != drawing_background_.green ||
                                    drawing.background.blue != drawing_background_.blue;
    if (background_changed) {
        // The persistent canvas was initially cleared with its default colour.
        // A new preset background therefore has to repaint every device pixel,
        // not only the current face ink region.
        dirty     = {0, 0, kCanvasWidth - 1, kCanvasHeight - 1};
        has_dirty = true;
    } else if (has_ink) {
        dirty     = ink_area;
        has_dirty = true;
        if (previous_ink_valid_) {
            unite(dirty, previous_ink_);
        }
    } else if (previous_ink_valid_) {
        dirty     = previous_ink_;
        has_dirty = true;
    }

    if (has_dirty) {
        expand(dirty);
        int64_t started_us = esp_timer_get_time();
        clearArea(dirty, drawing.background);
        clearMaskArea(dirty);
        last_stage_metrics_.clear_us = static_cast<uint32_t>(esp_timer_get_time() - started_us);
        if (has_ink) {
            started_us = esp_timer_get_time();
            drawInk(drawing, dirty, false);
            last_stage_metrics_.ink_us = static_cast<uint32_t>(esp_timer_get_time() - started_us);

            started_us = esp_timer_get_time();
            drawInk(drawing, dirty, true);
            last_stage_metrics_.coverage_us = static_cast<uint32_t>(esp_timer_get_time() - started_us);

            started_us = esp_timer_get_time();
            drawMaskedOccluders(drawing, dirty);
            last_stage_metrics_.occluder_us = static_cast<uint32_t>(esp_timer_get_time() - started_us);
        }
        lv_obj_invalidate_area(canvas_, &dirty);
    }

    previous_ink_       = ink_area;
    previous_ink_valid_ = has_ink;
    drawing_background_ = drawing.background;
#else
    lv_canvas_fill_bg(canvas_, toLvColor(drawing.background), LV_OPA_COVER);
    lv_obj_invalidate(canvas_);
#endif
}

#if LV_USE_VECTOR_GRAPHIC

void LvglFaceRenderer::clearArea(const lv_area_t& area, Color color)
{
    const uint32_t pixel  = (0xFFu << 24) | (static_cast<uint32_t>(color.red) << 16) |
                            (static_cast<uint32_t>(color.green) << 8) | static_cast<uint32_t>(color.blue);
    const uint32_t stride = draw_buffer_->header.stride / 4;
    auto* pixels          = reinterpret_cast<uint32_t*>(draw_buffer_->data);

    for (int32_t y = area.y1; y <= area.y2; ++y) {
        uint32_t* row = pixels + static_cast<size_t>(y) * stride + static_cast<size_t>(area.x1);
        std::fill(row, row + (area.x2 - area.x1 + 1), pixel);
    }
    // The canvas resides in PSRAM. Direct CPU writes must be made visible to
    // the display path just as lv_canvas_fill_bg() does for a full canvas.
    lv_draw_buf_flush_cache(draw_buffer_, &area);
}

void LvglFaceRenderer::clearMaskArea(const lv_area_t& area)
{
    const uint32_t stride = mask_draw_buffer_->header.stride / 4;
    auto* pixels          = reinterpret_cast<uint32_t*>(mask_draw_buffer_->data);
    for (int32_t y = area.y1; y <= area.y2; ++y) {
        uint32_t* row = pixels + static_cast<size_t>(y) * stride + static_cast<size_t>(area.x1);
        std::fill(row, row + (area.x2 - area.x1 + 1), 0u);
    }
    lv_draw_buf_flush_cache(mask_draw_buffer_, &area);
}

void LvglFaceRenderer::drawInk(const FaceDrawing& drawing, const lv_area_t& area, bool mask_only)
{
    lv_layer_t layer;
    lv_canvas_init_layer(mask_only ? mask_canvas_ : canvas_, &layer);
    layer._clip_area    = area;
    layer.phy_clip_area = area;

    lv_draw_vector_dsc_t* descriptor = lv_draw_vector_dsc_create(&layer);
    for (uint8_t index = 0; index < drawing.path_count; ++index) {
        const FacePath& path = drawing.paths[index];
        if (path.masked_occluder) continue;
        submitPath(descriptor, path, mask_only);
        if (mask_only) break;
    }
    // The first ordinary path is the authored outer face silhouette. It is the
    // exact colour mask needed by the lids: eyes, pupils, whiskers, and blush
    // are inside it, while a lid must never reveal outside it. Rasterising that
    // one contour avoids duplicating every interior vector path each frame.
    // Normal drawing still submits every ordinary path in painter order.
    lv_draw_vector(descriptor);
    lv_canvas_finish_layer(mask_only ? mask_canvas_ : canvas_, &layer);
    lv_draw_vector_dsc_delete(descriptor);
}

void LvglFaceRenderer::drawMaskedOccluders(const FaceDrawing& drawing, const lv_area_t& area)
{
    const uint32_t destination_stride = draw_buffer_->header.stride / 4;
    const uint32_t mask_stride        = mask_draw_buffer_->header.stride / 4;
    auto* destination                 = reinterpret_cast<uint32_t*>(draw_buffer_->data);
    const auto* mask                  = reinterpret_cast<const uint32_t*>(mask_draw_buffer_->data);
    // Lids inherit the actual face shell colour instead of maintaining a
    // duplicate colour in every occluder node. This keeps their composited
    // pixels visually continuous with the rendered outer face.
    Color face_color{};
    for (uint8_t index = 0; index < drawing.path_count; ++index) {
        if (!drawing.paths[index].masked_occluder) {
            face_color = drawing.paths[index].style.color;
            break;
        }
    }
    bool wrote = false;

    for (uint8_t index = 0; index < drawing.path_count; ++index) {
        const FacePath& path = drawing.paths[index];
        if (!path.masked_occluder || !path.style.fill || path.command_count == 0) continue;

        float min_x     = kDesignWidth;
        float min_y     = kDesignHeight;
        float max_x     = 0.0f;
        float max_y     = 0.0f;
        bool has_points = false;
        for (uint8_t command_index = 0; command_index < path.command_count; ++command_index) {
            const PathCommand& command = path.commands[command_index];
            const Vec2 points[3]       = {command.first, command.second, command.end};
            const uint8_t point_count =
                command.type == PathCommandType::Cubic
                    ? 3
                    : (command.type == PathCommandType::Move || command.type == PathCommandType::Line ? 1 : 0);
            for (uint8_t point_index = 0; point_index < point_count; ++point_index) {
                min_x      = std::min(min_x, points[point_index].x);
                min_y      = std::min(min_y, points[point_index].y);
                max_x      = std::max(max_x, points[point_index].x);
                max_y      = std::max(max_y, points[point_index].y);
                has_points = true;
            }
        }
        if (!has_points) continue;

        const int32_t x0           = std::max(area.x1, static_cast<int32_t>(std::floor(min_x)));
        const int32_t y0           = std::max(area.y1, static_cast<int32_t>(std::floor(min_y)));
        const int32_t x1           = std::min(area.x2, static_cast<int32_t>(std::ceil(max_x)));
        const int32_t y1           = std::min(area.y2, static_cast<int32_t>(std::ceil(max_y)));
        const uint8_t source_alpha = toOpacity(path.style.opacity);
        if (x0 > x1 || y0 > y1 || source_alpha == 0) continue;

        for (int32_t y = y0; y <= y1; ++y) {
            uint32_t* destination_row = destination + static_cast<size_t>(y) * destination_stride;
            const uint32_t* mask_row  = mask + static_cast<size_t>(y) * mask_stride;
            for (int32_t x = x0; x <= x1; ++x) {
                const uint8_t mask_alpha = static_cast<uint8_t>(mask_row[x] >> 24u);
                const uint8_t alpha      = static_cast<uint8_t>((uint16_t(mask_alpha) * source_alpha + 127u) / 255u);
                if (alpha == 0) continue;
                const uint32_t old = destination_row[x];
                const uint8_t red  = static_cast<uint8_t>(
                    (uint16_t(face_color.red) * alpha + uint16_t((old >> 16u) & 0xffu) * (255u - alpha) + 127u) / 255u);
                const uint8_t green = static_cast<uint8_t>(
                    (uint16_t(face_color.green) * alpha + uint16_t((old >> 8u) & 0xffu) * (255u - alpha) + 127u) /
                    255u);
                const uint8_t blue = static_cast<uint8_t>(
                    (uint16_t(face_color.blue) * alpha + uint16_t(old & 0xffu) * (255u - alpha) + 127u) / 255u);
                destination_row[x] = 0xff000000u | (uint32_t(red) << 16u) | (uint32_t(green) << 8u) | blue;
                wrote              = true;
            }
        }
    }
    if (wrote) lv_draw_buf_flush_cache(draw_buffer_, &area);
}

void LvglFaceRenderer::submitPath(lv_draw_vector_dsc_t* descriptor, const FacePath& path, bool mask_only)
{
    lv_vector_path_t* vector_path = lv_vector_path_create(LV_VECTOR_PATH_QUALITY_HIGH);

    for (uint8_t index = 0; index < path.command_count; ++index) {
        const PathCommand& command = path.commands[index];
        switch (command.type) {
            case PathCommandType::Move: {
                const lv_fpoint_t value = point(command.first);
                lv_vector_path_move_to(vector_path, &value);
                break;
            }
            case PathCommandType::Line: {
                const lv_fpoint_t value = point(command.first);
                lv_vector_path_line_to(vector_path, &value);
                break;
            }
            case PathCommandType::Cubic: {
                const lv_fpoint_t first  = point(command.first);
                const lv_fpoint_t second = point(command.second);
                const lv_fpoint_t end    = point(command.end);
                lv_vector_path_cubic_to(vector_path, &first, &second, &end);
                break;
            }
            case PathCommandType::Close:
                lv_vector_path_close(vector_path);
                break;
        }
    }

    if (mask_only) {
        PathStyle mask_style = path.style;
        mask_style.color     = {255, 255, 255};
        configure(descriptor, mask_style);
    } else {
        configure(descriptor, path.style);
    }
    lv_draw_vector_dsc_add_path(descriptor, vector_path);
    lv_vector_path_delete(vector_path);
}

#endif

lv_color_t LvglFaceRenderer::toLvColor(Color color)
{
    return lv_color_make(color.red, color.green, color.blue);
}

}  // namespace pet::face
