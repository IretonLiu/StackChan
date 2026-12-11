/*
 * SPDX-License-Identifier: MIT
 */
#include "pet_face_behaviour_controller.h"

namespace pet::behaviour {
namespace {

constexpr int16_t kHomeYaw               = 0;
constexpr int16_t kHomePitch             = 0;
constexpr int16_t kIdleGlancePitch       = 90;
constexpr int16_t kPettingPitch          = 260;
constexpr int16_t kStartledPitch         = 240;
constexpr int16_t kSleepPitch            = 30;
constexpr uint16_t kStartupSpeed         = 40;
constexpr uint16_t kWakeSpeed            = 75;
constexpr uint16_t kIdleGlanceSpeed      = 45;
constexpr uint16_t kIdleReturnSpeed      = 45;
constexpr uint16_t kPettingSpeed         = 260;
constexpr uint16_t kGentleReturnSpeed    = 105;
constexpr uint16_t kStartledSpeed        = 520;
constexpr uint16_t kSleepSpeed           = 140;
constexpr uint32_t kIdleGlanceHoldMs     = 4000;
constexpr uint32_t kStartledHoldMs       = 650;
constexpr uint32_t kServoSleepReleaseMs  = 1200;

PetFaceBehaviourOutput animation(PetFaceAnimationCommand command)
{
    PetFaceBehaviourOutput output;
    output.animation = command;
    return output;
}

}  // namespace

void PetFaceBehaviourController::commandServo(PetFaceBehaviourOutput& output, int16_t yaw, int16_t pitch,
                                               uint16_t speed)
{
    output.servo_move  = true;
    output.servo_yaw   = yaw;
    output.servo_pitch = pitch;
    output.servo_speed = speed;
}

PetFaceBehaviourOutput PetFaceBehaviourController::initialize(uint32_t now_ms)
{
    state_                       = PetFaceBehaviourState::Awake;
    last_interaction_ms_         = now_ms;
    happy_until_ms_              = 0;
    wake_until_ms_               = 0;
    saved_brightness_            = 0;
    happy_return_armed_          = false;
    pending_happy_               = false;
    pending_happy_release_       = false;
    brightness_overridden_       = false;
    servo_release_at_ms_         = 0;
    servo_return_at_ms_          = 0;
    servo_sleep_release_pending_ = false;
    servo_return_pending_        = false;
    idle_glance_return_pending_  = false;
    server_expression_active_    = false;
    processing_cue_active_       = false;
    audio_session_was_active_    = false;
    server_expression_           = PetExpression::Idle;
    server_expression_until_ms_  = 0;
    random_state_                = now_ms == 0 ? 0x4b495749u : now_ms ^ 0x4b495749u;
    next_idle_glance_ms_         = now_ms + nextIdleGlanceDelayMs();

    PetFaceBehaviourOutput output;
    output.servo_power_changed = true;
    output.servo_power         = true;
    commandServo(output, kHomeYaw, kHomePitch, kStartupSpeed);
    return output;
}

PetFaceBehaviourOutput PetFaceBehaviourController::handle(PetFaceInput input, uint32_t now_ms,
                                                           uint8_t current_brightness)
{
    const bool interrupted = server_expression_active_;
    cancelServerExpression();
    PetFaceBehaviourOutput output = handleLocal(input, now_ms, current_brightness);
    // A press/release may not select a local animation, but it must still
    // interrupt and clear a transient remote expression.
    if (interrupted && output.animation == PetFaceAnimationCommand::None) output.reset_expression = true;
    return output;
}

PetFaceBehaviourOutput PetFaceBehaviourController::handleLocal(PetFaceInput input, uint32_t now_ms,
                                                                uint8_t current_brightness)
{
    // A noisy head sensor or the settling servo can emit presses, releases,
    // swipes or shakes while the pet is sleeping. Only an explicit screen tap
    // or wake phrase can wake it locally; consume the other events harmlessly.
    if (state_ == PetFaceBehaviourState::Sleepy) {
        if (input != PetFaceInput::ScreenTap && input != PetFaceInput::WakeWord) return {};
        last_interaction_ms_ = now_ms;
        return beginWake(now_ms, input);
    }
    // Every direct control interaction postpones drowsiness, even where it
    // does not select an expression itself.
    last_interaction_ms_ = now_ms;
    if (state_ == PetFaceBehaviourState::Waking) {
        if (input == PetFaceInput::HeadStroke) pending_happy_ = true;
        if (input == PetFaceInput::HeadRelease && pending_happy_) pending_happy_release_ = true;
        return {};
    }

    switch (input) {
        case PetFaceInput::ScreenTap:
            // A screen tap is acknowledgement only; it intentionally does not
            // replace the real head-stroke route with Happy.
            return state_ == PetFaceBehaviourState::Awake ? animation(PetFaceAnimationCommand::ScreenTap)
                                                           : PetFaceBehaviourOutput{};
        case PetFaceInput::HeadStroke: {
            state_                     = PetFaceBehaviourState::Happy;
            happy_return_armed_        = false;
            servo_return_pending_      = false;
            idle_glance_return_pending_ = false;
            PetFaceBehaviourOutput output = animation(PetFaceAnimationCommand::HeadStroke);
            // Lean upward into the continuing stroke. The release event starts
            // the later, deliberately slow return rather than interrupting it.
            commandServo(output, kHomeYaw, kPettingPitch, kPettingSpeed);
            return output;
        }
        case PetFaceInput::HeadRelease:
            if (state_ == PetFaceBehaviourState::Happy) {
                happy_until_ms_      = now_ms + kHappyHoldMs;
                happy_return_armed_ = true;
            }
            return {};
        case PetFaceInput::Shake: {
            PetFaceBehaviourOutput output = animation(PetFaceAnimationCommand::Shake);
            commandServo(output, nextGlanceYaw() > 0 ? 220 : -220, kStartledPitch, kStartledSpeed);
            servo_return_pending_ = true;
            servo_return_at_ms_ = now_ms + kStartledHoldMs;
            return output;
        }
        case PetFaceInput::WakeWord:
            return animation(PetFaceAnimationCommand::ScreenTap);
        case PetFaceInput::HeadPress:
            return {};
    }
    (void)current_brightness;
    return {};
}

PetFaceBehaviourOutput PetFaceBehaviourController::idleServoMotion(uint32_t now_ms)
{
    if (idle_glance_return_pending_ && elapsed(now_ms, servo_return_at_ms_)) {
        idle_glance_return_pending_ = false;
        next_idle_glance_ms_        = now_ms + nextIdleGlanceDelayMs();
        PetFaceBehaviourOutput output;
        commandServo(output, kHomeYaw, kHomePitch, kIdleReturnSpeed);
        return output;
    }
    if (!idle_glance_return_pending_ && elapsed(now_ms, next_idle_glance_ms_)) {
        idle_glance_return_pending_ = true;
        servo_return_at_ms_        = now_ms + kIdleGlanceHoldMs;
        PetFaceBehaviourOutput output;
        commandServo(output, nextGlanceYaw(), kIdleGlancePitch, kIdleGlanceSpeed);
        return output;
    }
    return {};
}

PetExpressionPolicyResult PetFaceBehaviourController::beginServerExpression(const PetExpressionRequest& request,
                                                                            uint32_t now_ms, bool audio_session_active)
{
    if (!validExpressionRequest(request)) return PetExpressionPolicyResult::Invalid;
    if (state_ != PetFaceBehaviourState::Awake || (server_expression_active_ && !processing_cue_active_) ||
        (audio_session_active && request.expression == PetExpression::Sleepy)) return PetExpressionPolicyResult::Busy;
    // A real semantic request replaces the lightweight processing cue.
    processing_cue_active_ = false;
    server_expression_active_ = true;
    server_expression_ = request.expression;
    server_expression_until_ms_ = now_ms + request.duration_ms;
    return PetExpressionPolicyResult::Allowed;
}

PetExpressionPolicyResult PetFaceBehaviourController::beginProcessingCue(uint32_t now_ms)
{
    if (state_ != PetFaceBehaviourState::Awake || server_expression_active_) return PetExpressionPolicyResult::Busy;
    server_expression_active_ = true;
    processing_cue_active_ = true;
    server_expression_ = PetExpression::Alert;
    server_expression_until_ms_ = now_ms + kMinExpressionDurationMs;
    return PetExpressionPolicyResult::Allowed;
}

PetExpressionPolicyResult PetFaceBehaviourController::requestRest(uint32_t now_ms, uint8_t current_brightness,
                                                                   bool audio_session_active,
                                                                   PetFaceBehaviourOutput& output)
{
    output = {};
    if (audio_session_active) return PetExpressionPolicyResult::Busy;
    if (state_ == PetFaceBehaviourState::Sleepy) return PetExpressionPolicyResult::Allowed;
    // A direct touch or wake transition remains higher priority than remote rest.
    if (state_ != PetFaceBehaviourState::Awake) return PetExpressionPolicyResult::Busy;
    cancelServerExpression();
    output = beginSleep(now_ms, current_brightness);
    return PetExpressionPolicyResult::Allowed;
}

PetExpressionPolicyResult PetFaceBehaviourController::requestWake(uint32_t now_ms, PetFaceBehaviourOutput& output)
{
    output = {};
    if (state_ != PetFaceBehaviourState::Sleepy) return PetExpressionPolicyResult::Busy;
    last_interaction_ms_ = now_ms;
    output = beginWake(now_ms, PetFaceInput::WakeWord);
    return PetExpressionPolicyResult::Allowed;
}

void PetFaceBehaviourController::cancelServerExpression()
{
    server_expression_active_ = false;
    processing_cue_active_ = false;
    server_expression_until_ms_ = 0;
}

PetFaceBehaviourOutput PetFaceBehaviourController::advance(uint32_t now_ms, uint8_t current_brightness,
                                                            bool audio_session_active)
{
    // Count session time as activity and restart the full idle interval on
    // release. Presence without microphone ownership is not a session.
    if (audio_session_active || audio_session_was_active_) last_interaction_ms_ = now_ms;
    audio_session_was_active_ = audio_session_active;
    // Audio ownership or its release is not itself a wake event. A real wake
    // phrase is handled explicitly before capture starts.
    PetFaceBehaviourOutput output = advanceLocal(now_ms, current_brightness);
    if (server_expression_active_) {
        if (output.animation != PetFaceAnimationCommand::None) {
            // Local sleep and other behavior transitions have priority.
            cancelServerExpression();
        } else if ((audio_session_active && server_expression_ == PetExpression::Sleepy) ||
                   elapsed(now_ms, server_expression_until_ms_)) {
            cancelServerExpression();
            output.reset_expression = true;
        }
    }
    return output;
}

PetFaceBehaviourOutput PetFaceBehaviourController::advanceLocal(uint32_t now_ms, uint8_t current_brightness)
{
    if (state_ == PetFaceBehaviourState::Waking && elapsed(now_ms, wake_until_ms_)) {
        state_ = PetFaceBehaviourState::Awake;
        next_idle_glance_ms_ = now_ms + nextIdleGlanceDelayMs();
        if (pending_happy_) {
            state_                = PetFaceBehaviourState::Happy;
            happy_return_armed_   = pending_happy_release_;
            happy_until_ms_       = now_ms + kHappyHoldMs;
            pending_happy_        = false;
            pending_happy_release_ = false;
            PetFaceBehaviourOutput output = animation(PetFaceAnimationCommand::HeadStroke);
            commandServo(output, kHomeYaw, kPettingPitch, kPettingSpeed);
            return output;
        }
    }

    if (state_ == PetFaceBehaviourState::Happy && happy_return_armed_ && elapsed(now_ms, happy_until_ms_)) {
        state_              = PetFaceBehaviourState::Awake;
        happy_return_armed_ = false;
        next_idle_glance_ms_ = now_ms + nextIdleGlanceDelayMs();
        PetFaceBehaviourOutput output = animation(PetFaceAnimationCommand::HappyComplete);
        commandServo(output, kHomeYaw, kHomePitch, kGentleReturnSpeed);
        return output;
    }

    if (state_ == PetFaceBehaviourState::Sleepy) {
        if (servo_sleep_release_pending_ && elapsed(now_ms, servo_release_at_ms_)) {
            servo_sleep_release_pending_ = false;
            PetFaceBehaviourOutput output;
            output.servo_power_changed = true;
            output.servo_power         = false;
            return output;
        }
        return {};
    }

    if (state_ == PetFaceBehaviourState::Awake && servo_return_pending_ && elapsed(now_ms, servo_return_at_ms_)) {
        servo_return_pending_ = false;
        next_idle_glance_ms_ = now_ms + nextIdleGlanceDelayMs();
        PetFaceBehaviourOutput output;
        commandServo(output, kHomeYaw, kHomePitch, kGentleReturnSpeed);
        return output;
    }

    if (state_ == PetFaceBehaviourState::Awake && elapsed(now_ms, last_interaction_ms_ + kSleepAfterMs))
        return beginSleep(now_ms, current_brightness);

    return state_ == PetFaceBehaviourState::Awake ? idleServoMotion(now_ms) : PetFaceBehaviourOutput{};
}

PetFaceBehaviourOutput PetFaceBehaviourController::beginSleep(uint32_t now_ms, uint8_t current_brightness)
{
    state_ = PetFaceBehaviourState::Sleepy;
    saved_brightness_ = current_brightness;
    PetFaceBehaviourOutput output = animation(PetFaceAnimationCommand::SleepTimeout);
    output.brightness_changed = true;
    // Keep the face faintly visible, without ever brightening a dark display.
    output.brightness = saved_brightness_ == 0 ? 0 :
                        static_cast<uint8_t>(saved_brightness_ < 5 ? 1 : saved_brightness_ / 5u);
    brightness_overridden_ = true;
    commandServo(output, kHomeYaw, kSleepPitch, kSleepSpeed);
    servo_sleep_release_pending_ = true;
    servo_release_at_ms_ = now_ms + kServoSleepReleaseMs;
    return output;
}

PetFaceBehaviourOutput PetFaceBehaviourController::beginWake(uint32_t now_ms, PetFaceInput input)
{
    // The face goal owns its visual return. Keep the semantic input pending
    // until the authored wake handoff has completed, so a stroke that woke the
    // pet still selects Happy instead of being silently discarded.
    state_                        = PetFaceBehaviourState::Waking;
    wake_until_ms_                = now_ms + kWakeDurationMs;
    pending_happy_                = input == PetFaceInput::HeadStroke;
    pending_happy_release_        = false;
    servo_sleep_release_pending_  = false;
    servo_return_pending_         = false;
    idle_glance_return_pending_   = false;
    PetFaceBehaviourOutput output = animation(PetFaceAnimationCommand::Wake);
    output.brightness_changed     = true;
    output.brightness             = saved_brightness_;
    brightness_overridden_        = false;
    output.servo_power_changed    = true;
    output.servo_power            = true;
    commandServo(output, kHomeYaw, kHomePitch, kWakeSpeed);
    return output;
}

PetFaceBehaviourOutput PetFaceBehaviourController::shutdown()
{
    cancelServerExpression();
    PetFaceBehaviourOutput output;
    if (brightness_overridden_) {
        output.brightness_changed = true;
        output.brightness         = saved_brightness_;
        brightness_overridden_    = false;
    }
    output.servo_power_changed = true;
    output.servo_power         = false;
    return output;
}

uint32_t PetFaceBehaviourController::nextIdleGlanceDelayMs()
{
    random_state_ = random_state_ * 1664525u + 1013904223u;
    // Longer pauses and a slower, longer movement avoid rapid tiny jitters.
    return 26000u + random_state_ % 16001u;
}

int16_t PetFaceBehaviourController::nextGlanceYaw()
{
    random_state_ = random_state_ * 1664525u + 1013904223u;
    const int16_t magnitude = static_cast<int16_t>(260u + random_state_ % 81u);
    return (random_state_ & 0x80000000u) == 0 ? magnitude : static_cast<int16_t>(-magnitude);
}

bool PetFaceBehaviourController::elapsed(uint32_t now_ms, uint32_t deadline_ms)
{
    return static_cast<int32_t>(now_ms - deadline_ms) >= 0;
}

}  // namespace pet::behaviour
