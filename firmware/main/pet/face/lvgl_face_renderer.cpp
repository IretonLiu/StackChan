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

bool sameColor(Color first, Color second)
{
    return first.red == second.red && first.green == second.green && first.blue == second.blue;
}

bool extent(const FacePath& path, float& low_x, float& low_y, float& high_x, float& high_y)
{
    bool any_point = false;
    for (uint8_t index = 0; index < path.command_count; ++index) {
        const PathCommand& command = path.commands[index];
        const Vec2 points[3]       = {command.first, command.second, command.end};
        const uint8_t count =
            command.type == PathCommandType::Cubic
                ? 3
                : ((command.type == PathCommandType::Move || command.type == PathCommandType::Line) ? 1 : 0);
        for (uint8_t point_index = 0; point_index < count; ++point_index) {
            const Vec2& value = points[point_index];
            if (!any_point) {
                low_x = high_x = value.x;
                low_y = high_y = value.y;
                any_point      = true;
            } else {
                low_x  = std::min(low_x, value.x);
                low_y  = std::min(low_y, value.y);
                high_x = std::max(high_x, value.x);
                high_y = std::max(high_y, value.y);
            }
        }
    }
    return any_point;
}

bool overlaps(const FacePath& first, const FacePath& second)
{
    float first_low_x, first_low_y, first_high_x, first_high_y;
    float second_low_x, second_low_y, second_high_x, second_high_y;
    return extent(first, first_low_x, first_low_y, first_high_x, first_high_y) &&
           extent(second, second_low_x, second_low_y, second_high_x, second_high_y) && first_low_x < second_high_x &&
           second_low_x < first_high_x && first_low_y < second_high_y && second_low_y < first_high_y;
}

bool same(Vec2 first, Vec2 second)
{
    return first.x == second.x && first.y == second.y;
}

bool same(const PathStyle& first, const PathStyle& second)
{
    return sameColor(first.color, second.color) && first.opacity == second.opacity &&
           first.stroke_width == second.stroke_width && first.fill == second.fill && first.stroke == second.stroke;
}

bool same(const PathCommand& first, const PathCommand& second)
{
    return first.type == second.type && same(first.first, second.first) && same(first.second, second.second) &&
           same(first.end, second.end);
}

bool same(const FacePath& first, const FacePath& second)
{
    if (first.command_count != second.command_count || first.masked_occluder != second.masked_occluder ||
        first.layer != second.layer || !same(first.style, second.style))
        return false;
    for (uint8_t index = 0; index < first.command_count; ++index)
        if (!same(first.commands[index], second.commands[index])) return false;
    return true;
}

bool intersects(const lv_area_t& first, const lv_area_t& second)
{
    return first.x1 <= second.x2 && second.x1 <= first.x2 && first.y1 <= second.y2 && second.y1 <= first.y2;
}

bool pathArea(const FacePath& path, lv_area_t& result)
{
    float low_x, low_y, high_x, high_y;
    if (!extent(path, low_x, low_y, high_x, high_y)) return false;
    const float margin = (path.style.stroke ? path.style.stroke_width * 0.5f : 0.0f) + 2.0f;
    result.x1          = std::max<int32_t>(0, static_cast<int32_t>(std::floor(low_x - margin)));
    result.y1          = std::max<int32_t>(0, static_cast<int32_t>(std::floor(low_y - margin)));
    result.x2          = std::min<int32_t>(kCanvasWidth - 1, static_cast<int32_t>(std::ceil(high_x + margin)));
    result.y2          = std::min<int32_t>(kCanvasHeight - 1, static_cast<int32_t>(std::ceil(high_y + margin)));
    return result.x1 <= result.x2 && result.y1 <= result.y2;
}

void includeArea(const lv_area_t& area, lv_area_t& target, bool& has_target)
{
    if (has_target) {
        target.x1 = std::min(target.x1, area.x1);
        target.y1 = std::min(target.y1, area.y1);
        target.x2 = std::max(target.x2, area.x2);
        target.y2 = std::max(target.y2, area.y2);
    } else {
        target     = area;
        has_target = true;
    }
}

void includePathArea(const FacePath& path, lv_area_t& target, bool& has_target)
{
    lv_area_t path_area{};
    if (pathArea(path, path_area)) includeArea(path_area, target, has_target);
}

bool translatedVertically(const FacePath& previous, const FacePath& current, float& delta_y)
{
    if (!previous.masked_occluder || !current.masked_occluder || previous.command_count != current.command_count ||
        !same(previous.style, current.style))
        return false;
    bool found_point = false;
    for (uint8_t index = 0; index < current.command_count; ++index) {
        const PathCommand& before = previous.commands[index];
        const PathCommand& after  = current.commands[index];
        if (before.type != after.type) return false;
        const Vec2 previous_points[3] = {before.first, before.second, before.end};
        const Vec2 current_points[3]  = {after.first, after.second, after.end};
        const uint8_t count =
            after.type == PathCommandType::Cubic
                ? 3
                : ((after.type == PathCommandType::Move || after.type == PathCommandType::Line) ? 1 : 0);
        for (uint8_t point_index = 0; point_index < count; ++point_index) {
            const float delta_x = current_points[point_index].x - previous_points[point_index].x;
            const float y       = current_points[point_index].y - previous_points[point_index].y;
            if (std::abs(delta_x) > 0.0001f || (found_point && std::abs(y - delta_y) > 0.0001f)) return false;
            delta_y     = y;
            found_point = true;
        }
    }
    return found_point && std::abs(delta_y) > 0.0001f;
}

bool includeOccluderDelta(const FacePath& previous, const FacePath& current, lv_area_t& target, bool& has_target)
{
    float delta_y = 0.0f;
    float previous_low_x, previous_low_y, previous_high_x, previous_high_y;
    float current_low_x, current_low_y, current_high_x, current_high_y;
    if (!translatedVertically(previous, current, delta_y) ||
        !extent(previous, previous_low_x, previous_low_y, previous_high_x, previous_high_y) ||
        !extent(current, current_low_x, current_low_y, current_high_x, current_high_y))
        return false;

    const auto include_band = [&](float low_y, float high_y) {
        lv_area_t band{
            std::max<int32_t>(0, static_cast<int32_t>(std::floor(std::min(previous_low_x, current_low_x) - 2.0f))),
            std::max<int32_t>(0, static_cast<int32_t>(std::floor(low_y - 2.0f))),
            std::min<int32_t>(kCanvasWidth - 1,
                              static_cast<int32_t>(std::ceil(std::max(previous_high_x, current_high_x) + 2.0f))),
            std::min<int32_t>(kCanvasHeight - 1, static_cast<int32_t>(std::ceil(high_y + 2.0f))),
        };
        if (band.x1 <= band.x2 && band.y1 <= band.y2) includeArea(band, target, has_target);
    };
    // A translated rectangle changes only its entering and leaving edges. The
    // upper edge remains off-canvas for the authored lids, so this normally
    // reduces a 180px-high redraw to a few scanlines at the lower edge.
    include_band(std::min(previous_high_y, current_high_y), std::max(previous_high_y, current_high_y));
    include_band(std::min(previous_low_y, current_low_y), std::max(previous_low_y, current_low_y));
    return true;
}

bool needsOccluderMask(const FaceDrawing& drawing)
{
    const FacePath* shell = nullptr;
    for (uint8_t index = 0; index < drawing.path_count; ++index) {
        if (!drawing.paths[index].masked_occluder) {
            shell = &drawing.paths[index];
            break;
        }
    }
    if (shell == nullptr) return false;

    for (uint8_t occluder_index = 0; occluder_index < drawing.path_count; ++occluder_index) {
        const FacePath& occluder = drawing.paths[occluder_index];
        if (!occluder.masked_occluder || !occluder.style.fill || occluder.style.opacity <= 0.0f) continue;
        for (uint8_t path_index = 0; path_index < drawing.path_count; ++path_index) {
            const FacePath& path = drawing.paths[path_index];
            // The shell and same-colour details are visually unchanged by an
            // opaque lid. Only a differently coloured feature needs masking.
            if (path.masked_occluder || !path.style.fill || sameColor(path.style.color, shell->style.color)) continue;
            if (overlaps(occluder, path)) return true;
        }
    }
    return false;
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

    // A second alpha target preserves each authored lid's actual silhouette
    // (including rotation) before it is intersected with the face coverage.
    occluder_canvas_ = lv_canvas_create(parent);
    lv_obj_set_size(occluder_canvas_, static_cast<lv_coord_t>(kDesignWidth), static_cast<lv_coord_t>(kDesignHeight));
    lv_obj_add_flag(occluder_canvas_, LV_OBJ_FLAG_HIDDEN);
    occluder_draw_buffer_ =
        lv_draw_buf_create(static_cast<uint32_t>(kDesignWidth), static_cast<uint32_t>(kDesignHeight),
                           LV_COLOR_FORMAT_ARGB8888, LV_STRIDE_AUTO);
    lv_canvas_set_draw_buf(occluder_canvas_, occluder_draw_buffer_);

    clearArea({0, 0, kCanvasWidth - 1, kCanvasHeight - 1}, drawing_background_);
    clearMaskArea({0, 0, kCanvasWidth - 1, kCanvasHeight - 1});
    clearOccluderArea({0, 0, kCanvasWidth - 1, kCanvasHeight - 1});
    lv_obj_invalidate(canvas_);
#endif
}

LvglFaceRenderer::~LvglFaceRenderer()
{
#if LV_USE_VECTOR_GRAPHIC
    if (occluder_draw_buffer_) {
        lv_draw_buf_destroy(occluder_draw_buffer_);
    }
    if (mask_draw_buffer_) {
        lv_draw_buf_destroy(mask_draw_buffer_);
    }
    if (draw_buffer_) {
        lv_draw_buf_destroy(draw_buffer_);
    }
#endif
    if (occluder_canvas_) {
        lv_obj_delete(occluder_canvas_);
    }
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
    } else if (!previous_drawing_valid_) {
        if (has_ink) {
            dirty     = ink_area;
            has_dirty = true;
        }
    } else {
        const uint8_t count = std::max(drawing.path_count, previous_drawing_.path_count);
        for (uint8_t index = 0; index < count; ++index) {
            const bool has_current  = index < drawing.path_count;
            const bool has_previous = index < previous_drawing_.path_count;
            if (has_current && has_previous && same(drawing.paths[index], previous_drawing_.paths[index])) continue;
            if (has_current && has_previous &&
                includeOccluderDelta(previous_drawing_.paths[index], drawing.paths[index], dirty, has_dirty))
                continue;
            if (has_current) includePathArea(drawing.paths[index], dirty, has_dirty);
            if (has_previous) includePathArea(previous_drawing_.paths[index], dirty, has_dirty);
        }
    }

    const bool needs_occluder_mask = has_ink && needsOccluderMask(drawing);
    std::array<int16_t, kMaxFacePaths> layers{};
    uint8_t layer_count = 0;
    for (uint8_t path_index = 0; path_index < drawing.path_count; ++path_index) {
        const int16_t candidate = drawing.paths[path_index].layer;
        uint8_t insertion = 0;
        while (insertion < layer_count && layers[insertion] < candidate) ++insertion;
        if (insertion < layer_count && layers[insertion] == candidate) continue;
        for (uint8_t move = layer_count; move > insertion; --move) layers[move] = layers[move - 1];
        layers[insertion] = candidate;
        ++layer_count;
    }
    if (has_dirty) {
        expand(dirty);
        int64_t started_us = esp_timer_get_time();
        clearArea(dirty, drawing.background);
        if (needs_occluder_mask) {
            clearMaskArea(dirty);
            clearOccluderArea(dirty);
        }
        last_stage_metrics_.clear_us = static_cast<uint32_t>(esp_timer_get_time() - started_us);
        if (has_ink) {
            if (needs_occluder_mask) {
                started_us = esp_timer_get_time();
                drawInk(drawing, dirty, true);
                last_stage_metrics_.coverage_us = static_cast<uint32_t>(esp_timer_get_time() - started_us);
            }
            for (uint8_t layer_index = 0; layer_index < layer_count; ++layer_index) {
                started_us = esp_timer_get_time();
                drawInk(drawing, dirty, false, layers[layer_index]);
                last_stage_metrics_.ink_us += static_cast<uint32_t>(esp_timer_get_time() - started_us);
                if (needs_occluder_mask) {
                    started_us = esp_timer_get_time();
                    drawMaskedOccluders(drawing, dirty, layers[layer_index]);
                    last_stage_metrics_.occluder_us += static_cast<uint32_t>(esp_timer_get_time() - started_us);
                }
            }
        }
        lv_obj_invalidate_area(canvas_, &dirty);
    }

    previous_drawing_       = drawing;
    previous_drawing_valid_ = true;
    drawing_background_     = drawing.background;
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

void LvglFaceRenderer::clearOccluderArea(const lv_area_t& area)
{
    const uint32_t stride = occluder_draw_buffer_->header.stride / 4;
    auto* pixels          = reinterpret_cast<uint32_t*>(occluder_draw_buffer_->data);
    for (int32_t y = area.y1; y <= area.y2; ++y) {
        uint32_t* row = pixels + static_cast<size_t>(y) * stride + static_cast<size_t>(area.x1);
        std::fill(row, row + (area.x2 - area.x1 + 1), 0u);
    }
    lv_draw_buf_flush_cache(occluder_draw_buffer_, &area);
}

void LvglFaceRenderer::drawInk(const FaceDrawing& drawing, const lv_area_t& area, bool mask_only, int16_t path_layer)
{
    lv_layer_t layer;
    lv_canvas_init_layer(mask_only ? mask_canvas_ : canvas_, &layer);
    layer._clip_area    = area;
    layer.phy_clip_area = area;

    lv_draw_vector_dsc_t* descriptor = lv_draw_vector_dsc_create(&layer);
    for (uint8_t index = 0; index < drawing.path_count; ++index) {
        const FacePath& path = drawing.paths[index];
        if (path.masked_occluder || (!mask_only && path.layer != path_layer)) continue;
        lv_area_t path_area{};
        if (pathArea(path, path_area) && intersects(path_area, area)) {
            submitPath(descriptor, path, mask_only);
        }
        // The coverage layer is the first ordinary path (the face shell),
        // whether or not this particular dirty band intersects it.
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

void LvglFaceRenderer::drawMaskedOccluders(const FaceDrawing& drawing, const lv_area_t& area, int16_t layer)
{
    bool has_occluder = false;
    for (uint8_t index = 0; index < drawing.path_count; ++index)
        has_occluder |= drawing.paths[index].masked_occluder && drawing.paths[index].layer == layer;
    if (!has_occluder) return;
    clearOccluderArea(area);
    // Rasterize each authored lid into an alpha target first. The old fast
    // path used its control-point bounding box, which turned a rotated sleepy
    // lid back into an upright rectangle.
    lv_layer_t vector_layer;
    lv_canvas_init_layer(occluder_canvas_, &vector_layer);
    vector_layer._clip_area                 = area;
    vector_layer.phy_clip_area              = area;
    lv_draw_vector_dsc_t* descriptor = lv_draw_vector_dsc_create(&vector_layer);
    for (uint8_t index = 0; index < drawing.path_count; ++index) {
        const FacePath& path = drawing.paths[index];
        if (!path.masked_occluder || path.layer != layer) continue;
        lv_area_t path_area{};
        if (pathArea(path, path_area) && intersects(path_area, area)) submitPath(descriptor, path, true);
    }
    lv_draw_vector(descriptor);
    lv_canvas_finish_layer(occluder_canvas_, &vector_layer);
    lv_draw_vector_dsc_delete(descriptor);

    const uint32_t destination_stride = draw_buffer_->header.stride / 4;
    const uint32_t mask_stride        = mask_draw_buffer_->header.stride / 4;
    const uint32_t occluder_stride    = occluder_draw_buffer_->header.stride / 4;
    auto* destination                 = reinterpret_cast<uint32_t*>(draw_buffer_->data);
    const auto* mask                  = reinterpret_cast<const uint32_t*>(mask_draw_buffer_->data);
    const auto* occluder              = reinterpret_cast<const uint32_t*>(occluder_draw_buffer_->data);
    Color face_color{};
    for (uint8_t index = 0; index < drawing.path_count; ++index) {
        if (!drawing.paths[index].masked_occluder) {
            face_color = drawing.paths[index].style.color;
            break;
        }
    }

    // The vector edge is antialiased, but blending that partial coverage over
    // a dark eye leaves a visible fringe on the LCD. Expand lid coverage by
    // one device pixel before face-silhouette clipping, so the antialiased
    // edge blends face colour rather than the feature beneath it.
    const auto dilatedLidAlpha = [&](int32_t x, int32_t y) {
        uint8_t maximum = 0;
        for (int32_t offset_y = -1; offset_y <= 1; ++offset_y) {
            const int32_t sample_y = y + offset_y;
            if (sample_y < area.y1 || sample_y > area.y2) continue;
            const uint32_t* sample_row = occluder + static_cast<size_t>(sample_y) * occluder_stride;
            for (int32_t offset_x = -1; offset_x <= 1; ++offset_x) {
                const int32_t sample_x = x + offset_x;
                if (sample_x < area.x1 || sample_x > area.x2) continue;
                maximum = std::max(maximum, static_cast<uint8_t>(sample_row[sample_x] >> 24u));
            }
        }
        return maximum;
    };

    bool wrote = false;
    for (int32_t y = area.y1; y <= area.y2; ++y) {
        uint32_t* destination_row = destination + static_cast<size_t>(y) * destination_stride;
        const uint32_t* mask_row  = mask + static_cast<size_t>(y) * mask_stride;
        for (int32_t x = area.x1; x <= area.x2; ++x) {
            const uint8_t lid_alpha  = dilatedLidAlpha(x, y);
            const uint8_t mask_alpha = static_cast<uint8_t>(mask_row[x] >> 24u);
            const uint8_t alpha      = static_cast<uint8_t>((uint16_t(lid_alpha) * mask_alpha + 127u) / 255u);
            if (alpha == 0) continue;
            const uint32_t old = destination_row[x];
            const uint8_t red  = static_cast<uint8_t>(
                (uint16_t(face_color.red) * alpha + uint16_t((old >> 16u) & 0xffu) * (255u - alpha) + 127u) / 255u);
            const uint8_t green = static_cast<uint8_t>(
                (uint16_t(face_color.green) * alpha + uint16_t((old >> 8u) & 0xffu) * (255u - alpha) + 127u) / 255u);
            const uint8_t blue = static_cast<uint8_t>(
                (uint16_t(face_color.blue) * alpha + uint16_t(old & 0xffu) * (255u - alpha) + 127u) / 255u);
            destination_row[x] = 0xff000000u | (uint32_t(red) << 16u) | (uint32_t(green) << 8u) | blue;
            wrote              = true;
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
