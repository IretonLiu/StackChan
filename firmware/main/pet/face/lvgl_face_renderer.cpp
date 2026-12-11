/*
 * SPDX-License-Identifier: MIT
 */
#include "lvgl_face_renderer.h"

#include "face_outline_coverage.h"
#include "face_pixel_compositor.h"
#include "glyph_paths.h"
#include "pixel_face_rasterizer.h"
#include <sdkconfig.h>

#include <esp_attr.h>
#include <esp_heap_caps.h>
#include <esp_log.h>
#include <esp_timer.h>

#include <algorithm>
#include <array>
#include <cmath>
#include <cstdint>
#include <cstring>
#include <new>

namespace pet::face {
namespace {

constexpr int32_t kCanvasWidth  = static_cast<int32_t>(kDesignWidth);
constexpr int32_t kCanvasHeight = static_cast<int32_t>(kDesignHeight);
constexpr uint8_t kCubicSteps   = 12;
constexpr size_t kMaxSegments   = kMaxPathCommands * kCubicSteps;
constexpr uint8_t kMaxCachedSpansPerRow = 4;

struct Segment {
    Vec2 first{};
    Vec2 second{};
};

struct CachedSpan {
    // Horizontal endpoints in 1/16-pixel units; end is exclusive.
    int16_t first_q4 = 0;
    int16_t end_q4 = 0;
};

template <uint8_t Subrows = 1>
struct CachedPath {
    std::array<std::array<CachedSpan, kMaxCachedSpansPerRow>, kCanvasHeight * Subrows> rows{};
    std::array<uint8_t, kCanvasHeight * Subrows> counts{};
    uint32_t geometry_hash = 0;
    bool valid             = false;
    bool overflow          = false;
};

// One renderer is active at a time. Keeping its immutable scanline cache in
// internal RAM avoids repeated floating-point Bézier intersection work and
// does not consume the face buffers' PSRAM bandwidth.
DRAM_ATTR static std::array<CachedPath<>, kMaxFacePaths> s_cached_paths{};
// Bounded to the body and two outer appendages; PSRAM avoids consuming scarce
// internal RAM. The renderer supports only one active instance.
constexpr uint8_t kOutlineSubrows = 4;
constexpr size_t kOutlinePathLimit = 3;
using OutlineCaches = std::array<CachedPath<kOutlineSubrows>, kOutlinePathLimit>;
static OutlineCaches* s_outline_caches = nullptr;

Vec2 cubic(Vec2 first, Vec2 control_first, Vec2 control_second, Vec2 end, float t)
{
    const float inverse = 1.0f - t;
    return {inverse * inverse * inverse * first.x + 3.0f * inverse * inverse * t * control_first.x +
                3.0f * inverse * t * t * control_second.x + t * t * t * end.x,
            inverse * inverse * inverse * first.y + 3.0f * inverse * inverse * t * control_first.y +
                3.0f * inverse * t * t * control_second.y + t * t * t * end.y};
}

bool extent(const FacePath& path, float& low_x, float& low_y, float& high_x, float& high_y)
{
    bool any = false;
    for (uint8_t index = 0; index < path.command_count; ++index) {
        const PathCommand& command = path.commands[index];
        const Vec2 points[3]       = {command.first, command.second, command.end};
        const uint8_t count = command.type == PathCommandType::Cubic
                                  ? 3
                                  : ((command.type == PathCommandType::Move || command.type == PathCommandType::Line)
                                         ? 1
                                         : 0);
        for (uint8_t point = 0; point < count; ++point) {
            const Vec2 value = points[point];
            if (!any) {
                low_x = high_x = value.x;
                low_y = high_y = value.y;
                any = true;
            } else {
                low_x = std::min(low_x, value.x);
                low_y = std::min(low_y, value.y);
                high_x = std::max(high_x, value.x);
                high_y = std::max(high_y, value.y);
            }
        }
    }
    return any;
}

bool pathArea(const FacePath& path, lv_area_t& area)
{
    float low_x, low_y, high_x, high_y;
    if (!extent(path, low_x, low_y, high_x, high_y)) return false;
    area.x1 = std::max<int32_t>(0, static_cast<int32_t>(std::floor(low_x)) - 1);
    area.y1 = std::max<int32_t>(0, static_cast<int32_t>(std::floor(low_y)) - 1);
    area.x2 = std::min<int32_t>(kCanvasWidth - 1, static_cast<int32_t>(std::ceil(high_x)) + 1);
    area.y2 = std::min<int32_t>(kCanvasHeight - 1, static_cast<int32_t>(std::ceil(high_y)) + 1);
    return area.x1 <= area.x2 && area.y1 <= area.y2;
}

bool intersects(const lv_area_t& first, const lv_area_t& second)
{
    return first.x1 <= second.x2 && second.x1 <= first.x2 && first.y1 <= second.y2 && second.y1 <= first.y2;
}

void include(const lv_area_t& source, lv_area_t& target, bool& has_target)
{
    if (!has_target) {
        target = source;
        has_target = true;
        return;
    }
    target.x1 = std::min(target.x1, source.x1);
    target.y1 = std::min(target.y1, source.y1);
    target.x2 = std::max(target.x2, source.x2);
    target.y2 = std::max(target.y2, source.y2);
}

bool drawingBounds(const FaceDrawing& drawing, lv_area_t& area)
{
    bool any = false;
    for (uint8_t index = 0; index < drawing.path_count; ++index) {
        lv_area_t path_area{};
        if (pathArea(drawing.paths[index], path_area)) include(path_area, area, any);
    }
    return any;
}

bool buildSegments(const FacePath& path, std::array<Segment, kMaxSegments>& segments, uint16_t& count)
{
    count = 0;
    Vec2 current{};
    Vec2 start{};
    bool open = false;
    const auto append = [&](Vec2 first, Vec2 second) {
        if (count == segments.size()) return false;
        segments[count++] = {first, second};
        return true;
    };
    for (uint8_t index = 0; index < path.command_count; ++index) {
        const PathCommand& command = path.commands[index];
        switch (command.type) {
            case PathCommandType::Move:
                current = start = command.first;
                open = true;
                break;
            case PathCommandType::Line:
                if (!open || !append(current, command.first)) return false;
                current = command.first;
                break;
            case PathCommandType::Cubic: {
                if (!open) return false;
                const Vec2 cubic_start = current;
                for (uint8_t step = 1; step <= kCubicSteps; ++step) {
                    const Vec2 next = cubic(cubic_start, command.first, command.second, command.end,
                                            static_cast<float>(step) / static_cast<float>(kCubicSteps));
                    if (!append(current, next)) return false;
                    current = next;
                }
                break;
            }
            case PathCommandType::Close:
                if (open && !append(current, start)) return false;
                open = false;
                break;
        }
    }
    return count >= 3;
}

uint32_t geometryHash(const FacePath& path)
{
    uint32_t hash = 2166136261u;
    const auto* bytes = reinterpret_cast<const uint8_t*>(path.commands.data());
    for (size_t index = 0; index < size_t(path.command_count) * sizeof(PathCommand); ++index) {
        hash = (hash ^ bytes[index]) * 16777619u;
    }
    return (hash ^ path.command_count) * 16777619u;
}

template <uint8_t Subrows>
void buildCachedPath(const FacePath& path, CachedPath<Subrows>& cache)
{
    // Clear only row counts; constructing a full four-sample cache temporary
    // here would overflow the LVGL task stack. Unused span slots are ignored.
    cache.counts.fill(0);
    cache.overflow = false;
    cache.geometry_hash = geometryHash(path);
    cache.valid = true;
    std::array<Segment, kMaxSegments> segments{};
    uint16_t segment_count = 0;
    if (!buildSegments(path, segments, segment_count)) {
        cache.overflow = true;
        return;
    }
    std::array<float, kMaxSegments> intersections{};
    lv_area_t bounds{};
    if (!pathArea(path, bounds)) return;
    for (int32_t row = bounds.y1 * Subrows; row < (bounds.y2 + 1) * Subrows; ++row) {
        const float scan_y = (static_cast<float>(row) + 0.5f) / Subrows;
        uint16_t count = 0;
        for (uint16_t edge = 0; edge < segment_count; ++edge) {
            const Segment& segment = segments[edge];
            if ((segment.first.y > scan_y) == (segment.second.y > scan_y)) continue;
            const float value = segment.first.x + (segment.second.x - segment.first.x) * (scan_y - segment.first.y) /
                                                      (segment.second.y - segment.first.y);
            uint16_t insertion = count++;
            while (insertion > 0 && intersections[insertion - 1] > value) {
                intersections[insertion] = intersections[insertion - 1];
                --insertion;
            }
            intersections[insertion] = value;
        }
        for (uint16_t pair = 0; pair + 1 < count; pair += 2) {
            const int32_t first = std::clamp<int32_t>(static_cast<int32_t>(std::lround(intersections[pair] * 16.0f)),
                                                      0, kCanvasWidth * 16);
            const int32_t end = std::clamp<int32_t>(static_cast<int32_t>(std::lround(intersections[pair + 1] * 16.0f)),
                                                    0, kCanvasWidth * 16);
            if (first >= end) continue;
            uint8_t& span_count = cache.counts[row];
            if (span_count == kMaxCachedSpansPerRow) {
                cache.overflow = true;
                return;
            }
            cache.rows[row][span_count++] = {static_cast<int16_t>(first), static_cast<int16_t>(end)};
        }
    }
}

template <typename Paint>
void rasterizeScanline(const FacePath& path, CachedPath<>& cache, const lv_area_t& clip, Paint&& paint)
{
    if (!path.style.fill || path.style.opacity <= 0.0f) return;
    if (!cache.valid || cache.geometry_hash != geometryHash(path)) buildCachedPath(path, cache);
    if (cache.overflow) return;
    for (int32_t y = clip.y1; y <= clip.y2; ++y) {
        for (uint8_t index = 0; index < cache.counts[y]; ++index) {
            const CachedSpan& span = cache.rows[y][index];
            const int32_t first = std::max<int32_t>(clip.x1, span.first_q4 / 16);
            const int32_t last = std::min<int32_t>(clip.x2, (span.end_q4 - 1) / 16);
            if (first > last) continue;
            if (first == last) {
                paint(first, y, scanlineCoverageQ4(span.first_q4, span.end_q4, first));
                continue;
            }
            paint(first, y, scanlineCoverageQ4(span.first_q4, span.end_q4, first));
            for (int32_t x = first + 1; x < last; ++x) paint(x, y, uint8_t{16});
            paint(last, y, scanlineCoverageQ4(span.first_q4, span.end_q4, last));
        }
    }
}

// Four vertical samples improve outer coverage without filtering nearby pixels.
template <typename Paint>
void rasterizeOutline(const FacePath& path, CachedPath<kOutlineSubrows>& cache, const lv_area_t& clip, Paint&& paint)
{
    if (!path.style.fill || path.style.opacity <= 0.0f) return;
    if (!cache.valid || cache.geometry_hash != geometryHash(path)) buildCachedPath(path, cache);
    if (cache.overflow) {
        ESP_LOGE("PetFace", "outline scanline cache overflow");
        return;
    }
    std::array<uint8_t, kCanvasWidth> edges{};
    std::array<int16_t, kCanvasWidth + 1> delta{};
    for (int32_t y = clip.y1; y <= clip.y2; ++y) {
        std::fill(edges.begin() + clip.x1, edges.begin() + clip.x2 + 1, uint8_t{0});
        std::fill(delta.begin() + clip.x1, delta.begin() + clip.x2 + 1, int16_t{0});
        for (uint8_t sub = 0; sub < kOutlineSubrows; ++sub) {
            const int32_t row = y * kOutlineSubrows + sub;
            for (uint8_t index = 0; index < cache.counts[row]; ++index) {
                const CachedSpan& span = cache.rows[row][index];
                accumulateOutlineSpan(edges.data(), delta.data(), clip.x1, clip.x2, span.first_q4, span.end_q4);
            }
        }
        int16_t interior = 0;
        for (int32_t x = clip.x1; x <= clip.x2; ++x) {
            interior += delta[x];
            const uint8_t alpha = resolveOutlineCoverage(static_cast<uint8_t>(interior + edges[x]));
            if (alpha != 0) paint(x, y, alpha);
        }
    }
}

}  // namespace

struct LvglFaceRenderer::PixelState {
    PixelFaceRasterizer rasterizer{};
    PixelFaceRasterizer::Frame current{};
    PixelFaceRasterizer::Frame previous{};
    bool current_valid = false;
    bool previous_valid = false;
#if CONFIG_PET_PIXEL_STATUS
    PixelStatusOverlay status{};
    bool status_dirty = false;
#endif
};

LvglFaceRenderer::LvglFaceRenderer(lv_obj_t* parent)
{
#if CONFIG_PET_PIXEL_FACE
    void* pixel_memory = heap_caps_calloc(1, sizeof(PixelState), MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    if (pixel_memory != nullptr) {
        pixel_state_ = new (pixel_memory) PixelState{};
        canvas_ = lv_canvas_create(parent);
        lv_obj_set_size(canvas_, kDesignWidth, kDesignHeight);
        lv_obj_align(canvas_, LV_ALIGN_CENTER, 0, 0);
        lv_obj_remove_flag(canvas_, LV_OBJ_FLAG_SCROLLABLE);
        lv_obj_add_flag(canvas_, LV_OBJ_FLAG_CLICKABLE);
        lv_obj_add_flag(canvas_, LV_OBJ_FLAG_EVENT_BUBBLE);
        draw_buffer_ = lv_draw_buf_create(kDesignWidth, kDesignHeight, LV_COLOR_FORMAT_RGB565, LV_STRIDE_AUTO);
        if (draw_buffer_ != nullptr) {
            lv_canvas_set_draw_buf(canvas_, draw_buffer_);
            drawing_background_ = {248, 245, 237};
            clearArea({0, 0, kCanvasWidth - 1, kCanvasHeight - 1}, drawing_background_);
            lv_obj_invalidate(canvas_);
            ESP_LOGI("PetFace", "experimental 53x40 pixel renderer enabled");
            return;
        }
        lv_obj_delete(canvas_);
        canvas_ = nullptr;
        pixel_state_->~PixelState();
        heap_caps_free(pixel_state_);
        pixel_state_ = nullptr;
    }
    ESP_LOGE("PetFace", "pixel renderer allocation failed; falling back to smooth renderer");
#endif
    if (s_outline_caches != nullptr) {
        ESP_LOGE("PetFace", "multiple face renderers are not supported");
        return;
    }
    void* memory = heap_caps_calloc(1, sizeof(OutlineCaches), MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    if (memory == nullptr) {
        ESP_LOGE("PetFace", "could not allocate outline scanline cache in PSRAM");
        return;
    }
    s_outline_caches = new (memory) OutlineCaches{};
    owns_outline_caches_ = true;
    canvas_ = lv_canvas_create(parent);
    lv_obj_set_size(canvas_, static_cast<lv_coord_t>(kDesignWidth), static_cast<lv_coord_t>(kDesignHeight));
    lv_obj_align(canvas_, LV_ALIGN_CENTER, 0, 0);
    lv_obj_remove_flag(canvas_, LV_OBJ_FLAG_SCROLLABLE);
    lv_obj_add_flag(canvas_, LV_OBJ_FLAG_CLICKABLE);
    lv_obj_add_flag(canvas_, LV_OBJ_FLAG_EVENT_BUBBLE);

    draw_buffer_ = lv_draw_buf_create(static_cast<uint32_t>(kDesignWidth), static_cast<uint32_t>(kDesignHeight),
                                      LV_COLOR_FORMAT_RGB565, LV_STRIDE_AUTO);
    coverage_buffer_ = lv_draw_buf_create(static_cast<uint32_t>(kDesignWidth), static_cast<uint32_t>(kDesignHeight),
                                          LV_COLOR_FORMAT_L8, LV_STRIDE_AUTO);
    if (draw_buffer_ != nullptr) lv_canvas_set_draw_buf(canvas_, draw_buffer_);
    drawing_background_ = {248, 245, 237};
    if (draw_buffer_ != nullptr) clearArea({0, 0, kCanvasWidth - 1, kCanvasHeight - 1}, drawing_background_);
    if (coverage_buffer_ != nullptr) clearCoverageArea({0, 0, kCanvasWidth - 1, kCanvasHeight - 1});
    lv_obj_invalidate(canvas_);
}

LvglFaceRenderer::~LvglFaceRenderer()
{
    if (pixel_state_ != nullptr) {
        pixel_state_->~PixelState();
        heap_caps_free(pixel_state_);
        pixel_state_ = nullptr;
    }
    if (coverage_buffer_ != nullptr) lv_draw_buf_destroy(coverage_buffer_);
    if (draw_buffer_ != nullptr) lv_draw_buf_destroy(draw_buffer_);
    if (canvas_ != nullptr) lv_obj_delete(canvas_);
    if (owns_outline_caches_ && s_outline_caches != nullptr) {
        s_outline_caches->~OutlineCaches();
        heap_caps_free(s_outline_caches);
        s_outline_caches = nullptr;
    }
}

void LvglFaceRenderer::render(const FacePose& pose)
{
    render(buildFaceDrawing(pose));
}

void LvglFaceRenderer::clearArea(const lv_area_t& area, Color color)
{
    const uint32_t stride = draw_buffer_->header.stride / 2;
    auto* pixels = reinterpret_cast<uint16_t*>(draw_buffer_->data);
    for (int32_t y = area.y1; y <= area.y2; ++y) {
        uint16_t* row = pixels + static_cast<size_t>(y) * stride + static_cast<size_t>(area.x1);
        std::fill(row, row + area.x2 - area.x1 + 1, packRgb565(color));
    }
}

void LvglFaceRenderer::clearCoverageArea(const lv_area_t& area)
{
    const uint32_t stride = coverage_buffer_->header.stride;
    auto* pixels = reinterpret_cast<uint8_t*>(coverage_buffer_->data);
    for (int32_t y = area.y1; y <= area.y2; ++y) {
        uint8_t* row = pixels + static_cast<size_t>(y) * stride + static_cast<size_t>(area.x1);
        std::fill(row, row + area.x2 - area.x1 + 1, uint8_t{0});
    }
}

bool LvglFaceRenderer::pixelStatusEnabled() const
{
#if CONFIG_PET_PIXEL_STATUS
    return pixel_state_ != nullptr;
#else
    return false;
#endif
}

void LvglFaceRenderer::updatePixelStatus(PixelStatus status)
{
#if CONFIG_PET_PIXEL_STATUS
    if (pixel_state_ != nullptr && pixel_state_->status.update(status)) {
        pixel_state_->status_dirty = true;
        if (pixel_state_->current_valid) presentPixel();
    }
#else
    (void)status;
#endif
}

void LvglFaceRenderer::renderPixel(const FaceDrawing& drawing)
{
    last_stage_metrics_ = {};
    if (pixel_state_ == nullptr || draw_buffer_ == nullptr) return;
    const int64_t started = esp_timer_get_time();
    if (!pixel_state_->rasterizer.render(drawing, pixel_state_->current)) {
        ESP_LOGE("PetFace", "pixel face rasterization failed; preserving previous frame");
        return;
    }
    last_stage_metrics_.ink_us = static_cast<uint32_t>(esp_timer_get_time() - started);
    pixel_state_->current_valid = true;
    presentPixel();
}

void LvglFaceRenderer::presentPixel()
{
    if (pixel_state_ == nullptr || draw_buffer_ == nullptr || !pixel_state_->current_valid) return;
    auto dirty = pixelGridDifference(pixel_state_->current.data(), pixel_state_->previous.data(),
                                     pixel_state_->previous_valid);
#if CONFIG_PET_PIXEL_STATUS
    if (pixel_state_->status_dirty) PixelStatusOverlay::includeDirty(dirty);
#endif
    if (dirty.empty()) return;
    const int64_t expand_started = esp_timer_get_time();
    auto* pixels = reinterpret_cast<uint16_t*>(draw_buffer_->data);
    const uint32_t stride = draw_buffer_->header.stride / 2;
    // Fill each changed cell directly into the display canvas; the 1px grid
    // is part of that expansion, not a second full-screen filter. Adjacent
    // cells usually share a color, so avoid repeated float blending.
    uint16_t last_color=0, last_line=0;
    bool line_valid=false;
    for (int y=dirty.top; y<=dirty.bottom; ++y) {
        for (int x=dirty.left; x<=dirty.right; ++x) {
            uint16_t color = pixel_state_->current[y * PixelGrid::kWidth + x];
#if CONFIG_PET_PIXEL_STATUS
            const uint8_t status_index=pixel_state_->status.indexAt(x,y);
            if (status_index != PixelStatusOverlay::Transparent) color=PixelStatusOverlay::rgb565(status_index);
#endif
            if (!line_valid || color != last_color) {
                last_line=sourceOverRgb565({96,100,100}, .25f, color);
                last_color=color;
                line_valid=true;
            }
            const uint16_t line=last_line;
            const int sx=PixelGrid::screenX(x), sy=PixelGrid::screenY(y);
            for (int dy=0; dy<PixelGrid::kScale; ++dy) {
                uint16_t* row=pixels+static_cast<size_t>(sy+dy)*stride+sx;
                row[0]=line;
                std::fill(row+1,row+PixelGrid::kScale,dy == 0 ? line : color);
            }
        }
    }
    const lv_area_t area{PixelGrid::screenX(dirty.left), PixelGrid::screenY(dirty.top),
                         PixelGrid::screenX(dirty.right)+PixelGrid::kScale-1,
                         PixelGrid::screenY(dirty.bottom)+PixelGrid::kScale-1};
    lv_draw_buf_flush_cache(draw_buffer_, &area);
    lv_obj_invalidate_area(canvas_, &area);
    pixel_state_->previous = pixel_state_->current;
    pixel_state_->previous_valid = true;
#if CONFIG_PET_PIXEL_STATUS
    pixel_state_->status_dirty = false;
#endif
    last_stage_metrics_.clear_us = static_cast<uint32_t>(esp_timer_get_time() - expand_started);
}

void LvglFaceRenderer::render(const FaceDrawing& drawing)
{
    if (pixel_state_ != nullptr) {
        renderPixel(drawing);
        return;
    }
    last_stage_metrics_ = {};
    if (!owns_outline_caches_ || s_outline_caches == nullptr || draw_buffer_ == nullptr || coverage_buffer_ == nullptr || drawing.path_count == 0 ||
        drawing.path_count > kMaxFacePaths)
        return;

    lv_area_t dirty{};
    bool has_dirty = false;
    if (!previous_drawing_valid_) {
        has_dirty = drawingBounds(drawing, dirty);
    } else {
        const uint8_t count = std::max(drawing.path_count, previous_drawing_.path_count);
        for (uint8_t index = 0; index < count; ++index) {
            const bool has_current = index < drawing.path_count;
            const bool has_previous = index < previous_drawing_.path_count;
            if (has_current && has_previous &&
                std::memcmp(&drawing.paths[index], &previous_drawing_.paths[index], sizeof(FacePath)) == 0)
                continue;
            lv_area_t path_area{};
            if (has_current && pathArea(drawing.paths[index], path_area)) include(path_area, dirty, has_dirty);
            if (has_previous && pathArea(previous_drawing_.paths[index], path_area)) include(path_area, dirty, has_dirty);
        }
    }
    const bool background_changed = drawing.background.red != drawing_background_.red ||
                                    drawing.background.green != drawing_background_.green ||
                                    drawing.background.blue != drawing_background_.blue;
    if (background_changed) {
        dirty = {0, 0, kCanvasWidth - 1, kCanvasHeight - 1};
        has_dirty = true;
    }
    if (!has_dirty) return;

    dirty.x1 = std::max<int32_t>(0, dirty.x1 - 1);
    dirty.y1 = std::max<int32_t>(0, dirty.y1 - 1);
    dirty.x2 = std::min<int32_t>(kCanvasWidth - 1, dirty.x2 + 1);
    dirty.y2 = std::min<int32_t>(kCanvasHeight - 1, dirty.y2 + 1);

    int64_t started = esp_timer_get_time();
    clearArea(dirty, drawing.background);
    clearCoverageArea(dirty);
    last_stage_metrics_.clear_us = static_cast<uint32_t>(esp_timer_get_time() - started);

    uint8_t shell_index = drawing.path_count;
    for (uint8_t index = 0; index < drawing.path_count; ++index) {
        if (!drawing.paths[index].masked_occluder) {
            shell_index = index;
            break;
        }
    }
    if (shell_index == drawing.path_count) return;
    const FacePath* shell = &drawing.paths[shell_index];

    // Select the shell and up to two same-colored shapes extending beyond its
    // bounds (the authored ears). Keep interior features on their old path.
    std::array<int8_t, kMaxFacePaths> outline_slot{};
    outline_slot.fill(-1);
    outline_slot[shell_index] = 0;
    size_t outline_count = 1;
    lv_area_t shell_area{};
    if (pathArea(*shell, shell_area)) {
        for (uint8_t index = 0; index < drawing.path_count && outline_count < kOutlinePathLimit; ++index) {
            const FacePath& path = drawing.paths[index];
            lv_area_t area{};
            if (index == shell_index || path.masked_occluder || path.layer != shell->layer ||
                path.style.color.red != shell->style.color.red || path.style.color.green != shell->style.color.green ||
                path.style.color.blue != shell->style.color.blue || !pathArea(path, area)) continue;
            if (area.x1 < shell_area.x1 || area.y1 < shell_area.y1 ||
                area.x2 > shell_area.x2 || area.y2 > shell_area.y2)
                outline_slot[index] = static_cast<int8_t>(outline_count++);
        }
    }
    static bool outline_selection_logged = false;
    if (!outline_selection_logged) {
        ESP_LOGI("PetFace", "four-row outline sampling enabled for %u paths", static_cast<unsigned>(outline_count));
        outline_selection_logged = true;
    }
    const auto raster = [&](uint8_t index, auto&& paint) {
        lv_area_t area{};
        if (!pathArea(drawing.paths[index], area) || !intersects(area, dirty)) return;
        const lv_area_t clip{std::max(area.x1, dirty.x1), std::max(area.y1, dirty.y1),
                             std::min(area.x2, dirty.x2), std::min(area.y2, dirty.y2)};
        if (outline_slot[index] >= 0)
            rasterizeOutline(drawing.paths[index], (*s_outline_caches)[outline_slot[index]], clip, paint);
        else
            rasterizeScanline(drawing.paths[index], s_cached_paths[index], clip, paint);
    };

    const uint32_t coverage_stride = coverage_buffer_->header.stride;
    auto* coverage = reinterpret_cast<uint8_t*>(coverage_buffer_->data);
    started = esp_timer_get_time();
    raster(shell_index, [&](int32_t x, int32_t y, uint8_t alpha) {
        coverage[static_cast<size_t>(y) * coverage_stride + static_cast<size_t>(x)] = alpha;
    });
    last_stage_metrics_.coverage_us = static_cast<uint32_t>(esp_timer_get_time() - started);

    std::array<uint8_t, kMaxFacePaths> order{};
    for (uint8_t index = 0; index < drawing.path_count; ++index) order[index] = index;
    std::stable_sort(order.begin(), order.begin() + drawing.path_count,
                     [&](uint8_t first, uint8_t second) { return drawing.paths[first].layer < drawing.paths[second].layer; });

    const uint32_t destination_stride = draw_buffer_->header.stride / 2;
    auto* destination = reinterpret_cast<uint16_t*>(draw_buffer_->data);
    const Color face_color = shell->style.color;
    const uint16_t packed_face = packRgb565(face_color);
    for (uint8_t ordered = 0; ordered < drawing.path_count; ++ordered) {
        const FacePath& path = drawing.paths[order[ordered]];
        lv_area_t path_area{};
        if (!pathArea(path, path_area) || !intersects(path_area, dirty)) continue;
        started = esp_timer_get_time();
        if (path.masked_occluder) {
            raster(order[ordered], [&](int32_t x, int32_t y, uint8_t alpha) {
                const size_t offset = static_cast<size_t>(y) * destination_stride + static_cast<size_t>(x);
                const uint8_t mask = coverage[static_cast<size_t>(y) * coverage_stride + static_cast<size_t>(x)];
                if (mask != 0) {
                    // Eyelids normally overwrite the eye. During waking their
                    // authored opacity fades to zero, so apply that authored
                    // transparency rather than treating every non-zero spring
                    // value as a fully closed lid.
                    destination[offset] = compositeMaskedCoverageRgb565(
                        face_color, packed_face, path.style.opacity, alpha, mask, destination[offset]);
                }
            });
            last_stage_metrics_.occluder_us += static_cast<uint32_t>(esp_timer_get_time() - started);
        } else {
            const uint16_t packed_color = packRgb565(path.style.color);
            const auto paint = [&](int32_t x, int32_t y, uint8_t alpha) {
                const size_t offset = static_cast<size_t>(y) * destination_stride + static_cast<size_t>(x);
                destination[offset] = path.style.opacity >= 1.0f && alpha == 16
                                          ? packed_color
                                          : sourceOverRgb565(path.style.color, path.style.opacity * alpha / 16.0f,
                                                             destination[offset]);
            };
            if (order[ordered] == shell_index) {
                // Shell coverage was already rasterized for eyelid clipping.
                // Reuse it at the shell's original painter-order position.
                const int32_t x1 = std::max(path_area.x1, dirty.x1);
                const int32_t x2 = std::min(path_area.x2, dirty.x2);
                const int32_t y1 = std::max(path_area.y1, dirty.y1);
                const int32_t y2 = std::min(path_area.y2, dirty.y2);
                for (int32_t y = y1; y <= y2; ++y) {
                    for (int32_t x = x1; x <= x2; ++x) {
                        const uint8_t alpha = coverage[static_cast<size_t>(y) * coverage_stride + static_cast<size_t>(x)];
                        if (alpha != 0) paint(x, y, alpha);
                    }
                }
            } else {
                raster(order[ordered], paint);
            }
            last_stage_metrics_.ink_us += static_cast<uint32_t>(esp_timer_get_time() - started);
        }
    }

    lv_draw_buf_flush_cache(draw_buffer_, &dirty);
    lv_obj_invalidate_area(canvas_, &dirty);
    previous_drawing_       = drawing;
    previous_drawing_valid_ = true;
    drawing_background_     = drawing.background;
}

}  // namespace pet::face
