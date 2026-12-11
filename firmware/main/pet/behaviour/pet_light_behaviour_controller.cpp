/*
 * SPDX-License-Identifier: MIT
 */
#include "pet_light_behaviour_controller.h"

#include <algorithm>

namespace pet::behaviour {
namespace {

constexpr uint32_t kUpdateIntervalMs = 80;
constexpr uint32_t kAlertDurationMs = 750;
constexpr uint32_t kStartledDurationMs = 650;
constexpr uint32_t kWakeDurationMs = 800;
constexpr int16_t kYawMotionThreshold = 4;

constexpr uint32_t kIdleBlue = 0x12304A;
constexpr uint32_t kArmedCyan = 0x00BFC8;
constexpr uint32_t kBrightCyan = 0x00FFFF;
constexpr uint32_t kDimCyan = 0x00545A;
constexpr uint32_t kHappyPink = 0xFF5C96;
constexpr uint32_t kAlertYellow = 0xFFD21F;
constexpr uint32_t kStartledAmber = 0xFF9D00;
constexpr uint32_t kSessionRed = 0xC00000;
// Decorative lighting is intentionally much dimmer; the recording indicator
// remains unscaled so microphone ownership stays conspicuous.
constexpr uint8_t kDecorativeBrightnessPercent = 15;

bool elapsed(uint32_t now_ms, uint32_t deadline_ms)
{
    return static_cast<int32_t>(now_ms - deadline_ms) >= 0;
}

}  // namespace

void PetLightBehaviourController::initialize(uint32_t now_ms)
{
    override_          = Override::None;
    override_until_ms_ = 0;
    next_update_ms_    = now_ms;
    yaw_valid_         = false;
    last_output_valid_ = false;
    session_active_    = false;
}

void PetLightBehaviourController::notifyBehaviourCommand(PetFaceAnimationCommand command, uint32_t now_ms)
{
    switch (command) {
        case PetFaceAnimationCommand::ScreenTap:
            override_          = Override::Alert;
            override_until_ms_ = now_ms + kAlertDurationMs;
            break;
        case PetFaceAnimationCommand::HeadStroke:
            override_ = Override::Happy;
            break;
        case PetFaceAnimationCommand::HappyComplete:
            if (override_ == Override::Happy) override_ = Override::None;
            break;
        case PetFaceAnimationCommand::Shake:
            override_          = Override::Startled;
            override_until_ms_ = now_ms + kStartledDurationMs;
            break;
        case PetFaceAnimationCommand::SleepTimeout:
            override_ = Override::Sleep;
            break;
        case PetFaceAnimationCommand::Wake:
            override_          = Override::Wake;
            override_until_ms_ = now_ms + kWakeDurationMs;
            break;
        case PetFaceAnimationCommand::None:
            return;
    }
    // State changes should be visible immediately rather than waiting for the
    // normal pulse cadence.
    next_update_ms_ = now_ms;
}

PetLightOutput PetLightBehaviourController::advance(uint32_t now_ms, bool servo_power_enabled, bool servo_moving,
                                                     int16_t current_yaw, bool session_active)
{
    if (session_active != session_active_) {
        session_active_ = session_active;
        next_update_ms_ = now_ms;
    }
    if ((override_ == Override::Alert || override_ == Override::Startled || override_ == Override::Wake) &&
        elapsed(now_ms, override_until_ms_))
        override_ = Override::None;

    if (!yaw_valid_) {
        previous_yaw_ = current_yaw;
        yaw_valid_ = true;
    }
    const int16_t yaw_delta = static_cast<int16_t>(current_yaw - previous_yaw_);
    previous_yaw_ = current_yaw;

    if (!elapsed(now_ms, next_update_ms_)) return {};
    next_update_ms_ = now_ms + kUpdateIntervalMs;

    // The recording indicator takes precedence over decorative/emotion lights.
    if (session_active_) return emit(kSessionRed, kSessionRed);

    switch (override_) {
        case Override::Happy: {
            const uint32_t color = scale(kHappyPink, pulse(now_ms, 700, 45, 100));
            return emit(color, color);
        }
        case Override::Startled: {
            const uint32_t color = scale(kStartledAmber, pulse(now_ms, 240, 25, 100));
            return emit(color, color);
        }
        case Override::Alert: {
            const uint32_t color = scale(kAlertYellow, pulse(now_ms, 420, 35, 100));
            return emit(color, color);
        }
        case Override::Sleep:
            return emit(0, 0);
        case Override::Wake: {
            const uint32_t color = scale(kArmedCyan, pulse(now_ms, 600, 35, 100));
            return emit(color, color);
        }
        case Override::None:
            break;
    }

    if (!servo_power_enabled) return emit(kIdleBlue, kIdleBlue);
    if (!servo_moving) return emit(kArmedCyan, kArmedCyan);

    if (yaw_delta > kYawMotionThreshold) return emit(kBrightCyan, kDimCyan);
    if (yaw_delta < -kYawMotionThreshold) return emit(kDimCyan, kBrightCyan);
    return emit(kBrightCyan, kBrightCyan);
}

uint32_t PetLightBehaviourController::scale(uint32_t rgb, uint8_t amount)
{
    const auto channel = [amount](uint32_t value) { return (value * amount + 50u) / 100u; };
    return (channel((rgb >> 16u) & 0xffu) << 16u) | (channel((rgb >> 8u) & 0xffu) << 8u) |
           channel(rgb & 0xffu);
}

uint8_t PetLightBehaviourController::pulse(uint32_t now_ms, uint32_t period_ms, uint8_t minimum, uint8_t maximum)
{
    const uint32_t phase = now_ms % period_ms;
    const uint32_t half = period_ms / 2u;
    const uint32_t rising = phase <= half ? phase : period_ms - phase;
    const uint32_t range = maximum - minimum;
    return static_cast<uint8_t>(minimum + (2u * rising * range) / period_ms);
}

PetLightOutput PetLightBehaviourController::emit(uint32_t left_rgb, uint32_t right_rgb)
{
    if (!session_active_) {
        left_rgb = scale(left_rgb, kDecorativeBrightnessPercent);
        right_rgb = scale(right_rgb, kDecorativeBrightnessPercent);
    }
    PetLightOutput output;
    if (last_output_valid_ && left_rgb == last_left_rgb_ && right_rgb == last_right_rgb_) return output;
    last_left_rgb_ = left_rgb;
    last_right_rgb_ = right_rgb;
    last_output_valid_ = true;
    output.changed = true;
    output.left_rgb = left_rgb;
    output.right_rgb = right_rgb;
    return output;
}

}  // namespace pet::behaviour
