/*
 * SPDX-License-Identifier: MIT
 */
#include "lvgl_face_presenter.h"

#include <esp_timer.h>
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>
#include <lvgl.h>
#include <sdkconfig.h>
#if CONFIG_PET_PIXEL_STATUS
#include <hal/pet/pet_hardware.h>
#endif

namespace pet::face {

LvglFacePresenter::LvglFacePresenter(lv_obj_t* parent, FaceDrawingMailbox& mailbox)
    : mailbox_(mailbox), renderer_(parent)
{
    timer_ = lv_timer_create(&LvglFacePresenter::onTimer, kPresentationIntervalMs, this);
    // The initial drawing was published before construction. Do not leave the
    // opening face invisible until the first regular 67 ms timer interval.
    if (timer_ != nullptr) {
        lv_timer_ready(timer_);
    }
}

LvglFacePresenter::~LvglFacePresenter()
{
    if (timer_ != nullptr) {
        lv_timer_delete(timer_);
    }
}

LvglFacePresentationMetrics LvglFacePresenter::takeMetrics()
{
    LvglFacePresentationMetrics metrics;
    metrics.renders       = renders_.exchange(0, std::memory_order_relaxed);
    metrics.render_us     = render_us_.exchange(0, std::memory_order_relaxed);
    metrics.max_render_us = max_render_us_.exchange(0, std::memory_order_relaxed);
    metrics.clear_us      = clear_us_.exchange(0, std::memory_order_relaxed);
    metrics.ink_us        = ink_us_.exchange(0, std::memory_order_relaxed);
    metrics.coverage_us   = coverage_us_.exchange(0, std::memory_order_relaxed);
    metrics.occluder_us   = occluder_us_.exchange(0, std::memory_order_relaxed);
    metrics.min_stack_free_bytes =
        min_stack_free_bytes_.exchange(std::numeric_limits<uint32_t>::max(), std::memory_order_relaxed);
    if (metrics.min_stack_free_bytes == std::numeric_limits<uint32_t>::max()) {
        metrics.min_stack_free_bytes = 0;
    }
    return metrics;
}

void LvglFacePresenter::onTimer(lv_timer_t* timer)
{
    auto* presenter = static_cast<LvglFacePresenter*>(lv_timer_get_user_data(timer));
    if (presenter != nullptr) {
        presenter->presentLatest();
    }
}

void LvglFacePresenter::presentLatest()
{
#if CONFIG_PET_PIXEL_STATUS
    const int64_t now=esp_timer_get_time();
    if (renderer_.pixelStatusEnabled() && (last_status_poll_us_ == 0 || now-last_status_poll_us_ >= 1000000)) {
        last_status_poll_us_=now;
        PixelStatus status{};
        switch (PetHardware::wifiStatus()) {
        case PetWifiStatus::Connected: status.wifi=PixelWifiStatus::Connected; break;
        case PetWifiStatus::Disconnected: status.wifi=PixelWifiStatus::Disconnected; break;
        case PetWifiStatus::Unknown: status.wifi=PixelWifiStatus::Unknown; break;
        }
        int percent=0;
        if (PetHardware::batteryLevel(percent)) status.battery_percent=percent;
        renderer_.updatePixelStatus(status);
    }
#endif
    FaceDrawingMailbox::ReadLease lease;
    if (!mailbox_.consumeLatest(lease)) {
        return;
    }

    const int64_t started_us = esp_timer_get_time();
    renderer_.render(*lease.drawing);
    // ESP-IDF returns bytes (unlike upstream FreeRTOS, which reports words).
    const uint32_t stack_free_bytes = uxTaskGetStackHighWaterMark(nullptr);
    recordRender(static_cast<uint32_t>(esp_timer_get_time() - started_us), stack_free_bytes,
                 renderer_.lastStageMetrics());
    mailbox_.release(lease);
}

void LvglFacePresenter::recordRender(uint32_t elapsed_us, uint32_t stack_free_bytes,
                                     LvglFaceRenderStageMetrics stage_metrics)
{
    renders_.fetch_add(1, std::memory_order_relaxed);
    render_us_.fetch_add(elapsed_us, std::memory_order_relaxed);
    clear_us_.fetch_add(stage_metrics.clear_us, std::memory_order_relaxed);
    ink_us_.fetch_add(stage_metrics.ink_us, std::memory_order_relaxed);
    coverage_us_.fetch_add(stage_metrics.coverage_us, std::memory_order_relaxed);
    occluder_us_.fetch_add(stage_metrics.occluder_us, std::memory_order_relaxed);

    uint32_t previous = max_render_us_.load(std::memory_order_relaxed);
    while (previous < elapsed_us && !max_render_us_.compare_exchange_weak(
                                        previous, elapsed_us, std::memory_order_relaxed, std::memory_order_relaxed)) {
    }

    previous = min_stack_free_bytes_.load(std::memory_order_relaxed);
    while (previous > stack_free_bytes &&
           !min_stack_free_bytes_.compare_exchange_weak(previous, stack_free_bytes, std::memory_order_relaxed,
                                                        std::memory_order_relaxed)) {
    }
}

}  // namespace pet::face
