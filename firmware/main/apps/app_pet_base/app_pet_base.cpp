/*
 * SPDX-License-Identifier: MIT
 */
#include "app_pet_base.h"

#include <hal/pet/pet_hardware.h>
#include <hal/pet/pet_poc_wifi.h>
#include <hal/pet/pet_poc_server.h>
#include <hal/pet/pet_poc_audio_session.h>
#include <esp_heap_caps.h>
#include <esp_timer.h>
#include <pet/audio/pet_audio_player.h>
#include <pet/audio/pet_audio_programs.h>
#include <pet/audio/pet_speech_gate.h>
#include <pet/behaviour/pet_listening_cue.h>
#include <pet/behaviour/pet_reported_state.h>
#include <pet/preset/face_preset_registry.h>
#include <pet/preset/face_preset_renderer.h>
#include <pet/wake/pet_wake_sound.h>
#include <pet_generated/face_presets.generated.h>
#include <mooncake_log.h>
#include <smooth_lvgl.hpp>
#include <string_view>

using namespace smooth_ui_toolkit::lvgl_cpp;

namespace {
constexpr std::string_view kTag               = "ProjectKiwi";
constexpr uint32_t kStackChanUpdateIntervalMs = 20;
constexpr uint32_t kSleepFaceUpdateIntervalMs = 200;
constexpr uint32_t kFaceErrorLogIntervalMs    = 1000;
constexpr uint32_t kFaceDiagnosticsIntervalMs = 5000;
constexpr uint32_t kWakeWordCooldownMs        = 800;
constexpr uint32_t kPetBlue                   = 0x03070B;  // 15% of the normal idle blue

void accumulateMicros(uint32_t elapsed_us, uint32_t& total_us, uint32_t& maximum_us)
{
    total_us += elapsed_us;
    if (elapsed_us > maximum_us) maximum_us = elapsed_us;
}

const pet::audio::SoundProgram* soundFor(pet::behaviour::PetFaceAnimationCommand command)
{
    using Command = pet::behaviour::PetFaceAnimationCommand;
    using Sound = pet::audio::PetSoundId;
    switch (command) {
        case Command::ScreenTap:
            return &pet::audio::builtInSound(Sound::Tap);
        case Command::HeadStroke:
            return &pet::audio::builtInSound(Sound::Pet);
        case Command::Shake:
            return &pet::audio::builtInSound(Sound::Alert);
        case Command::SleepTimeout:
            return &pet::audio::builtInSound(Sound::Sleep);
        case Command::Wake:
            return &pet::audio::builtInSound(Sound::Wake);
        case Command::None:
        case Command::HappyComplete:
            return nullptr;
    }
    return nullptr;
}

pet::preset::FaceAnimationEvent animationEvent(pet::behaviour::PetFaceAnimationCommand command)
{
    using Command = pet::behaviour::PetFaceAnimationCommand;
    using Event = pet::preset::FaceAnimationEvent;
    switch (command) {
        case Command::ScreenTap:
            return Event::ScreenTap;
        case Command::HeadStroke:
            return Event::PetStroke;
        case Command::Shake:
            return Event::Shake;
        case Command::SleepTimeout:
            return Event::SleepTimeout;
        case Command::Wake:
            return Event::Wake;
        case Command::HappyComplete:
            return Event::HappyComplete;
        case Command::None:
            return Event::None;
    }
    return Event::None;
}

void logFaceMemory(std::string_view label)
{
    mclog::tagInfo(kTag,
                   "face memory {}: internal free={} largest={} min={} psram free={} largest={} min={}", label,
                   static_cast<unsigned>(heap_caps_get_free_size(MALLOC_CAP_INTERNAL)),
                   static_cast<unsigned>(heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL)),
                   static_cast<unsigned>(heap_caps_get_minimum_free_size(MALLOC_CAP_INTERNAL)),
                   static_cast<unsigned>(heap_caps_get_free_size(MALLOC_CAP_SPIRAM)),
                   static_cast<unsigned>(heap_caps_get_largest_free_block(MALLOC_CAP_SPIRAM)),
                   static_cast<unsigned>(heap_caps_get_minimum_free_size(MALLOC_CAP_SPIRAM)));
}
}  // namespace

AppPetBase::AppPetBase()
{
    setAppInfo().name = "Project Kiwi";
}

void AppPetBase::onCreate()
{
    mclog::tagInfo(kTag, "create Project Kiwi app");
}

pet::behaviour::PetExpressionSubmitResult AppPetBase::submitExpression(
    const pet::behaviour::PetExpressionRequest& request)
{
    if (!pet::behaviour::validExpressionRequest(request)) return pet::behaviour::PetExpressionSubmitResult::Invalid;
    if (!_accept_expressions.load(std::memory_order_acquire)) return pet::behaviour::PetExpressionSubmitResult::Busy;
    return _expression_mailbox.submit(request);
}

void AppPetBase::onOpen()
{
    mclog::tagInfo(kTag, "open Project Kiwi app");

    PetHardware::DisplayLock lock;

    _panel = std::make_unique<Container>(lv_screen_active());
    _panel->setSize(320, 240);
    _panel->setAlign(LV_ALIGN_CENTER);
    _panel->setBgColor(lv_color_hex(0x071018));
    _panel->setBorderWidth(0);
    _panel->setPaddingAll(0);
    lv_obj_add_event_cb(_panel->get(), &AppPetBase::onScreenTap, LV_EVENT_CLICKED, this);
#if CONFIG_PET_WATER_ANIMATION
    lv_obj_add_event_cb(_panel->get(), &AppPetBase::onScreenLongPress, LV_EVENT_LONG_PRESSED, this);
#endif

    _preset            = pet::preset::defaultFacePreset();
    const uint32_t now = PetHardware::millis();

    if (_preset == nullptr) {
        mclog::tagError(kTag, "no compiled face preset is registered");
        return;
    }

    pet::preset::FacePresetEvaluationError evaluation_error = pet::preset::FacePresetEvaluationError::None;
    if (!pet::preset::evaluateFacePreset(*_preset, 0, _preset_evaluation, &evaluation_error)) {
        mclog::tagError(kTag, "compiled face preset is invalid (error {})", static_cast<int>(evaluation_error));
        _preset = nullptr;
        return;
    }
    if (!pet::preset::initializeFaceAnimation(*_preset, _preset_evaluation, _animation_runtime) ||
        !pet::preset::advanceFaceAnimation(*_preset, 0.0f, _preset_evaluation, _animation_runtime) ||
        !pet::preset::buildFaceDrawing(_preset_evaluation, _preset_drawing)) {
        mclog::tagError(kTag, "compiled face animation cannot be initialized or rendered");
        _preset = nullptr;
        return;
    }
    if (!_drawing_mailbox.publish(_preset_drawing)) {
        mclog::tagError(kTag, "initial face drawing could not be published");
        _preset = nullptr;
        return;
    }
    _face_presenter = std::make_unique<pet::face::LvglFacePresenter>(_panel->get(), _drawing_mailbox);
    // Establish a known inert electrical state before the behaviour state
    // machine explicitly energizes and homes the head.
    PetHardware::enterSafeIdle(kPetBlue);
    applyBehaviourOutput(_behaviour.initialize(now), now);
    pet::behaviour::petReportedState.store(pet::behaviour::reportState(_behaviour.state()), std::memory_order_release);
    _lights.initialize(now);
    updateLights(now);
    _screen_tapped.store(false, std::memory_order_release);
    _screen_long_pressed.store(false, std::memory_order_release);
    _suppress_long_press_click.store(false, std::memory_order_release);
    _water_animation.cancel();
    _pose_dirty                    = false;
    _face_diagnostics.started_ms   = now;
    _wake_word_resume_ms           = 0;
    _pending_sound                  = nullptr;
    _wake_ack_pending               = false;
    _wake_fault_reported            = false;
    _poc_server_pending             = false;
    _poc_server_retry_ms            = 0;
    pet::behaviour::petProcessingCuePending.store(false, std::memory_order_release);
#if !CONFIG_PET_BASELINE_NO_WAKE
    if (pet::audio::petSpeechGate.busy()) {
        _wake_word_resume_ms = now + kWakeWordCooldownMs;
        mclog::tagWarn(kTag, "WakeNet waiting for speaker ownership to clear");
    } else if (!_wake_word.start()) {
        mclog::tagError(kTag, "WakeNet service failed to start");
    }
#else
    mclog::tagInfo(kTag, "pet-only performance baseline: wake disabled");
#endif
    logFaceMemory("open");

    _last_stackchan_update_ms = now;
    _last_face_update_ms      = now;
    pet::behaviour::PetExpressionRequest stale_request;
    static_cast<void>(_expression_mailbox.take(stale_request));
    _accept_expressions.store(true, std::memory_order_release);
}

void AppPetBase::onRunning()
{
    const uint32_t now        = PetHardware::millis();
    const uint8_t brightness  = PetHardware::displayBrightness();

#if CONFIG_PET_POC_WIFI
    // Run once outside the LVGL display lock. Wi-Fi association itself is
    // asynchronous; a failure never blocks local pet behavior.
    if (!_poc_wifi_attempted) {
        _poc_wifi_attempted = true;
        const esp_err_t result = pet::hardware::startPocWifi();
        if (result != ESP_OK) mclog::tagError(kTag, "PoC Wi-Fi initialization failed: {}", esp_err_to_name(result));
    }
#endif
#if CONFIG_PET_POC_SERVER
    // Presence is independent of microphone ownership. Retry without blocking
    // the local face loop when the server or Wi-Fi is unavailable.
    if (pet::hardware::pocWifiConnected() && !pet::hardware::pocServerConnectionActive() &&
        static_cast<int32_t>(now - _poc_server_retry_ms) >= 0) {
        _poc_server_retry_ms = now + 5000;
        if (!pet::hardware::startPocServerHandshake(false))
            mclog::tagWarn(kTag, "PoC presence connection could not start");
    }
#endif

    // Process remote requests before local inputs so a local interaction in
    // the same tick always wins.
    processServerExpression(now);
    if (pet::behaviour::petProcessingCuePending.exchange(false, std::memory_order_acq_rel) &&
        speechSessionActive() && _preset != nullptr &&
        _animation_runtime.active_goal == _animation_runtime.default_goal &&
        _behaviour.beginProcessingCue(now) == pet::behaviour::PetExpressionPolicyResult::Allowed) {
        if (pet::preset::dispatchFaceAnimationGoal(*_preset,
                pet::behaviour::expressionGoalId(pet::behaviour::PetExpression::Alert),
                _preset_evaluation, _animation_runtime, true))
            _pose_dirty = true;
        else {
            _behaviour.cancelServerExpression();
            mclog::tagError(kTag, "processing cue animation could not start");
        }
    }
    pet::behaviour::PetExpressionRequest expression_request;
    if (_expression_mailbox.take(expression_request)) {
        cancelWaterAnimation();
        if (startExpression(expression_request, now) != pet::behaviour::PetCommandStatus::Started)
            mclog::tagWarn(kTag, "expression request rejected by local policy");
    }

    if (_screen_tapped.exchange(false, std::memory_order_acq_rel)) {
        cancelWaterAnimation();
        if (_behaviour.state() == pet::behaviour::PetFaceBehaviourState::Sleepy)
            mclog::tagInfo(kTag, "sleep wake: screen tap");
        applyBehaviourOutput(_behaviour.handle(pet::behaviour::PetFaceInput::ScreenTap, now, brightness), now);
    }
    if (_wake_word.consumeDetected()) {
        cancelWaterAnimation();
        if (_behaviour.state() == pet::behaviour::PetFaceBehaviourState::Sleepy)
            mclog::tagInfo(kTag, "sleep wake: wake word");
#if CONFIG_PET_POC_SERVER
        _poc_server_pending = true;
#endif
        // Capture has stopped, but it may still own the I2S input for one
        // period. dispatchPendingAudio waits for that handoff before speaker
        // output so the CoreS3 duplex driver does not defer the write channel.
        applyBehaviourOutput(_behaviour.handle(pet::behaviour::PetFaceInput::WakeWord, now, brightness), now);
        _pending_sound = nullptr;  // The original acknowledgement has priority.
        _wake_ack_pending = true;
    }
    if (PetHardware::consumeHeadInteraction(PetHeadInteraction::Press)) {
        cancelWaterAnimation();
        applyBehaviourOutput(_behaviour.handle(pet::behaviour::PetFaceInput::HeadPress, now, brightness), now);
    }
    // Consume both directions unconditionally. Short-circuiting here leaves the
    // other direction latched, which replays a second stroke on the next tick.
    const bool swipe_forward  = PetHardware::consumeHeadInteraction(PetHeadInteraction::SwipeForward);
    const bool swipe_backward = PetHardware::consumeHeadInteraction(PetHeadInteraction::SwipeBackward);
    if (swipe_forward || swipe_backward) {
        cancelWaterAnimation();
        // Bound diagnostic output even if a noisy sensor generates repeated gestures.
        static uint32_t last_head_stroke_log_ms = 0;
        if (now - last_head_stroke_log_ms >= 2000) {
            mclog::tagInfo(kTag, "head-stroke input forward={} backward={}", swipe_forward, swipe_backward);
            last_head_stroke_log_ms = now;
        }
        applyBehaviourOutput(_behaviour.handle(pet::behaviour::PetFaceInput::HeadStroke, now, brightness), now);
    }
    if (PetHardware::consumeHeadInteraction(PetHeadInteraction::Release)) {
        cancelWaterAnimation();
        applyBehaviourOutput(_behaviour.handle(pet::behaviour::PetFaceInput::HeadRelease, now, brightness), now);
    }
    if (PetHardware::consumeShake()) {
        cancelWaterAnimation();
        applyBehaviourOutput(_behaviour.handle(pet::behaviour::PetFaceInput::Shake, now, brightness), now);
    }
#if CONFIG_PET_WATER_ANIMATION
    if (_screen_long_pressed.exchange(false, std::memory_order_acq_rel)) {
        const bool idle_goal=_preset != nullptr && _animation_runtime.active_goal == _animation_runtime.default_goal &&
                             !PetHardware::headMoving();
        if (pet::behaviour::WaterAnimation::mayStart(
                _behaviour.state() == pet::behaviour::PetFaceBehaviourState::Awake,
                _behaviour.serverExpressionActive(),speechSessionActive(),_poc_server_pending,idle_goal) &&
            _water_animation.start(now)) {
            _pose_dirty=true;
            mclog::tagInfo(kTag, "water-bottle demo started");
        } else {
            mclog::tagInfo(kTag, "water-bottle demo unavailable while busy or resting");
        }
    }
#endif
    applyBehaviourOutput(_behaviour.advance(now, brightness, speechSessionActive()), now);
    if (speechSessionActive() || _behaviour.serverExpressionActive() ||
        _behaviour.state() != pet::behaviour::PetFaceBehaviourState::Awake) cancelWaterAnimation();
    pet::behaviour::petReportedState.store(pet::behaviour::reportState(_behaviour.state()), std::memory_order_release);
    dispatchPendingAudio(now);
    const bool wake_fault = _wake_word.status() == pet::wake::PetWakeWordStatus::Fault;
    if (wake_fault && !_wake_fault_reported) {
        mclog::tagError(kTag, "WakeNet fault: wake phrase unavailable; check microphone/codec");
    }
    _wake_fault_reported = wake_fault;

    const uint32_t face_update_interval = _behaviour.state() == pet::behaviour::PetFaceBehaviourState::Sleepy
                                              ? kSleepFaceUpdateIntervalMs : kStackChanUpdateIntervalMs;
    if (_preset != nullptr && now - _last_face_update_ms >= face_update_interval) {
        const uint32_t face_tick_ms = now - _last_face_update_ms;
        const float delta_seconds   = static_cast<float>(face_tick_ms) / 1000.0f;
        _last_face_update_ms        = now;
        // A newly selected pose must render even if the spring barely moves on the first
        // frame, so the explicit dirty flag is OR-ed with the engine's movement report.
        const bool water_was_active = _water_animation.active();
        const auto water_frame = _water_animation.sample(now);
        const bool pose_dirty = _pose_dirty || (water_was_active && !water_frame.active);
        _pose_dirty           = false;
        bool changed          = false;
        ++_face_diagnostics.frames;
        _face_diagnostics.tick_ms += face_tick_ms;
        if (face_tick_ms > _face_diagnostics.max_tick_ms) _face_diagnostics.max_tick_ms = face_tick_ms;

        int64_t started_us = esp_timer_get_time();
        const bool evaluated = pet::preset::evaluateFacePreset(*_preset, 0, _preset_evaluation);
        accumulateMicros(static_cast<uint32_t>(esp_timer_get_time() - started_us), _face_diagnostics.evaluate_us,
                         _face_diagnostics.max_evaluate_us);

        started_us = esp_timer_get_time();
        const bool advanced = evaluated && pet::preset::advanceFaceAnimation(
            *_preset, delta_seconds, _preset_evaluation, _animation_runtime, &changed);
        accumulateMicros(static_cast<uint32_t>(esp_timer_get_time() - started_us), _face_diagnostics.advance_us,
                         _face_diagnostics.max_advance_us);

        // The app task is the sole producer. It builds at simulation cadence,
        // then replaces any pending state in the fixed mailbox. LVGL consumes
        // only the newest completed drawing on its own task.
        bool built = true;
        if (evaluated && advanced && (pose_dirty || changed || water_frame.active)) {
            started_us = esp_timer_get_time();
            built = pet::preset::buildFaceDrawing(_preset_evaluation, _preset_drawing);
            accumulateMicros(static_cast<uint32_t>(esp_timer_get_time() - started_us), _face_diagnostics.build_us,
                             _face_diagnostics.max_build_us);
            ++_face_diagnostics.builds;

            if (built) {
                // Happy's authored eyelid gap is narrower than a grid cell.
                // Give the pixel adapter a semantic hint without changing the
                // smooth pose, blink program or animation engine.
                const auto* goal = _animation_runtime.active_goal;
                _preset_drawing.pixel_widen_happy_eyes =
                    goal != nullptr && goal->id != nullptr && std::string_view(goal->id) == "happy";
                _preset_drawing.water_animation_active=water_frame.active;
                _preset_drawing.water_morph=water_frame.morph;
                _preset_drawing.water_shake_degrees=water_frame.shake_degrees;
                _preset_drawing.water_eye_offset=water_frame.eye_offset;
                started_us = esp_timer_get_time();
                const bool published = _drawing_mailbox.publish(_preset_drawing);
                accumulateMicros(static_cast<uint32_t>(esp_timer_get_time() - started_us),
                                 _face_diagnostics.publish_us, _face_diagnostics.max_publish_us);
                if (published) {
                    ++_face_diagnostics.publishes;
                } else {
                    ++_face_diagnostics.dropped_publishes;
                    _pose_dirty = true;
                }
            }
        }
        if (!evaluated || !advanced || !built) {
            ++_face_diagnostics.failures;
            // A degraded advance still commits the targets it could move, so keep the
            // next frame dirty to render that progress. Rate-limit the log when the
            // failure is persistent (for example, a hand-built preset that never validates).
            _pose_dirty = true;
            if (_last_face_error_ms == 0 || now - _last_face_error_ms >= kFaceErrorLogIntervalMs) {
                mclog::tagError(kTag, "face pose evaluation failed");
                _last_face_error_ms = now == 0 ? 1 : now;
            }
        }
        const uint32_t diagnostic_elapsed_ms = now - _face_diagnostics.started_ms;
        if (diagnostic_elapsed_ms >= kFaceDiagnosticsIntervalMs) {
            const uint32_t frames  = _face_diagnostics.frames;
            const uint32_t builds = _face_diagnostics.builds;
            const pet::face::LvglFacePresentationMetrics presentation_metrics =
                _face_presenter == nullptr ? pet::face::LvglFacePresentationMetrics{} : _face_presenter->takeMetrics();
            mclog::tagInfo(
                kTag,
                "face perf {}ms: simulation={} ({}/s) tick ms avg/max={}/{} published={}/{} dropped={} lvgl renders={} (target <={}/s) failures={} eval us avg/max={}/{} advance={}/{} build={}/{} publish={}/{} lvgl render={}/{} [clear/ink/mask/lids={}/{}/{}/{}] stack free min={}B",
                static_cast<unsigned>(diagnostic_elapsed_ms), static_cast<unsigned>(frames),
                static_cast<unsigned>(frames * 1000u / diagnostic_elapsed_ms),
                static_cast<unsigned>(frames == 0 ? 0 : _face_diagnostics.tick_ms / frames),
                static_cast<unsigned>(_face_diagnostics.max_tick_ms),
                static_cast<unsigned>(_face_diagnostics.publishes), static_cast<unsigned>(builds),
                static_cast<unsigned>(_face_diagnostics.dropped_publishes),
                static_cast<unsigned>(presentation_metrics.renders),
                static_cast<unsigned>(1000u / pet::face::LvglFacePresenter::kPresentationIntervalMs),
                static_cast<unsigned>(_face_diagnostics.failures),
                static_cast<unsigned>(frames == 0 ? 0 : _face_diagnostics.evaluate_us / frames),
                static_cast<unsigned>(_face_diagnostics.max_evaluate_us),
                static_cast<unsigned>(frames == 0 ? 0 : _face_diagnostics.advance_us / frames),
                static_cast<unsigned>(_face_diagnostics.max_advance_us),
                static_cast<unsigned>(builds == 0 ? 0 : _face_diagnostics.build_us / builds),
                static_cast<unsigned>(_face_diagnostics.max_build_us),
                static_cast<unsigned>(builds == 0 ? 0 : _face_diagnostics.publish_us / builds),
                static_cast<unsigned>(_face_diagnostics.max_publish_us),
                static_cast<unsigned>(presentation_metrics.renders == 0
                                          ? 0
                                          : presentation_metrics.render_us / presentation_metrics.renders),
                static_cast<unsigned>(presentation_metrics.max_render_us),
                static_cast<unsigned>(presentation_metrics.renders == 0
                                          ? 0
                                          : presentation_metrics.clear_us / presentation_metrics.renders),
                static_cast<unsigned>(presentation_metrics.renders == 0
                                          ? 0
                                          : presentation_metrics.ink_us / presentation_metrics.renders),
                static_cast<unsigned>(presentation_metrics.renders == 0
                                          ? 0
                                          : presentation_metrics.coverage_us / presentation_metrics.renders),
                static_cast<unsigned>(presentation_metrics.renders == 0
                                          ? 0
                                          : presentation_metrics.occluder_us / presentation_metrics.renders),
                static_cast<unsigned>(presentation_metrics.min_stack_free_bytes));
            logFaceMemory("sample");
            _face_diagnostics            = {};
            _face_diagnostics.started_ms = now;
        }
    }

    if (now - _last_stackchan_update_ms >= kStackChanUpdateIntervalMs) {
        _last_stackchan_update_ms = now;

        // Keeps hardware effects (including the LEDs) progressing without the
        // old XiaoZhi background task. Future pet behaviour runs above this call.
        PetHardware::update();
        updateLights(now);
    }
}

bool AppPetBase::speechSessionActive() const
{
    return _poc_server_pending || pet::hardware::pocServerSessionActive() ||
           pet::hardware::pocAudioSessionActive();
}

pet::behaviour::PetCommandStatus AppPetBase::startExpression(
    const pet::behaviour::PetExpressionRequest& request, uint32_t now_ms)
{
    using namespace pet::behaviour;
    if (!validExpressionRequest(request)) return PetCommandStatus::Invalid;
    if (_preset == nullptr) return PetCommandStatus::Unsupported;
    if (request.expression == PetExpression::Waking) {
        PetFaceBehaviourOutput wake;
        if (_behaviour.requestWake(now_ms, wake) != PetExpressionPolicyResult::Allowed) return PetCommandStatus::Busy;
        mclog::tagInfo(kTag, "sleep wake: server waking intent");
        applyBehaviourOutput(wake, now_ms);
        return PetCommandStatus::Started;
    }
    if (_animation_runtime.active_goal != _animation_runtime.default_goal && !_behaviour.processingCueActive())
        return PetCommandStatus::Busy;
    const auto decision = _behaviour.beginServerExpression(request, now_ms, speechSessionActive());
    if (decision == PetExpressionPolicyResult::Invalid) return PetCommandStatus::Invalid;
    if (decision != PetExpressionPolicyResult::Allowed) return PetCommandStatus::Busy;
    if (!pet::preset::dispatchFaceAnimationGoal(*_preset, expressionGoalId(request.expression),
                                                _preset_evaluation, _animation_runtime, true)) {
        _behaviour.cancelServerExpression();
        return PetCommandStatus::Unsupported;
    }
    _pose_dirty = true;
    return PetCommandStatus::Started;
}

void AppPetBase::processServerExpression(uint32_t now_ms)
{
    using namespace pet::behaviour;
    if (_has_pending_command_result) {
        const auto result = petCommandBridge.finish(_pending_command_result, _pending_command_status);
        if (result == PetCommandBridge::Finish::Retry) return;
        _has_pending_command_result = false;
    }
    PetCommand command;
    if (!petCommandBridge.take(command)) return;
    if (!petCommandBridge.isCurrent(command)) return;
    _pending_command_result = command;
    if (static_cast<uint32_t>(now_ms - command.received_ms) >= command.ttl_ms) {
        _pending_command_status = PetCommandStatus::Expired;
    } else if (command.kind == PetCommandKind::Rest) {
        PetFaceBehaviourOutput output;
        const auto decision = _behaviour.requestRest(now_ms, PetHardware::displayBrightness(), speechSessionActive(), output);
        if (decision == PetExpressionPolicyResult::Allowed) {
            applyBehaviourOutput(output, now_ms);
            _pending_command_status = PetCommandStatus::Started;
        } else {
            _pending_command_status = decision == PetExpressionPolicyResult::Busy ? PetCommandStatus::Busy
                                                                                   : PetCommandStatus::Invalid;
        }
    } else {
        _pending_command_status = startExpression(command.request, now_ms);
    }
    _has_pending_command_result = true;
    const auto result = petCommandBridge.finish(_pending_command_result, _pending_command_status);
    if (result != PetCommandBridge::Finish::Retry) _has_pending_command_result = false;
}

void AppPetBase::onScreenTap(lv_event_t* event)
{
    auto* app = static_cast<AppPetBase*>(lv_event_get_user_data(event));
    if (app != nullptr) {
        // A long press already requested the demo; its release must not also
        // produce a tap and immediately interrupt it.
        if (app->_suppress_long_press_click.exchange(false, std::memory_order_acq_rel)) return;
        // LVGL owns this callback; only hand the event to the app task.
        app->_screen_tapped.store(true, std::memory_order_release);
    }
}

void AppPetBase::onScreenLongPress(lv_event_t* event)
{
    auto* app=static_cast<AppPetBase*>(lv_event_get_user_data(event));
    if (app != nullptr) {
        app->_suppress_long_press_click.store(true, std::memory_order_release);
        app->_screen_long_pressed.store(true, std::memory_order_release);
    }
}

void AppPetBase::cancelWaterAnimation()
{
    if (_water_animation.active()) {
        _water_animation.cancel();
        _pose_dirty=true;
    }
}

void AppPetBase::applyBehaviourOutput(const pet::behaviour::PetFaceBehaviourOutput& output, uint32_t now_ms)
{
    if (output.animation != pet::behaviour::PetFaceAnimationCommand::None || output.reset_expression ||
        output.servo_move || output.servo_power_changed || output.brightness_changed) cancelWaterAnimation();
    // A power-on handshake verifies both real positions and stages a hold
    // before any behavior target. Failed arming leaves the rail off.
    if (output.servo_power_changed) {
        const bool applied = PetHardware::setServoPowerEnabled(output.servo_power);
        _servo_power_enabled = applied && output.servo_power;
        if (!applied) mclog::tagError(kTag, "servo arm failed; rail disabled and motion suppressed");
        else if (output.servo_power) mclog::tagInfo(kTag, "servo positions verified before enabling motion");
    }
    if (output.servo_move && _servo_power_enabled) {
        PetHardware::setHeadPose(output.servo_yaw, output.servo_pitch, output.servo_speed);
    }
    if (output.brightness_changed) {
        PetHardware::setDisplayBrightness(output.brightness);
    }
    // The LED policy follows semantic commands, including ones whose authored
    // face goal does not exist in this preset.
    _lights.notifyBehaviourCommand(output.animation, now_ms);
    if (output.reset_expression && _preset != nullptr) {
        if (!pet::preset::dispatchFaceAnimationGoal(*_preset, _preset->default_animation_goal_id,
                                                    _preset_evaluation, _animation_runtime)) {
            mclog::tagError(kTag, "cannot restore local expression");
        } else {
            _pose_dirty = true;
        }
    }
    const pet::preset::FaceAnimationEvent event = animationEvent(output.animation);
    if (event == pet::preset::FaceAnimationEvent::None || _preset == nullptr) return;
    if (!pet::preset::dispatchFaceAnimation(*_preset, event, _preset_evaluation, _animation_runtime)) {
        mclog::tagError(kTag, "compiled face animation rejected behaviour event {}",
                        static_cast<unsigned>(event));
        return;
    }
    _pose_dirty = true;
    if (const pet::audio::SoundProgram* sound = soundFor(output.animation); sound != nullptr) {
        // I2S microphone ownership is exclusive during a server session;
        // keep local face/servo/LED events, but do not play a competing cue.
        if (pet::hardware::pocServerSessionActive() || _poc_server_pending || pet::audio::petSpeechGate.busy()) return;
        // The wake capture task owns the I2S input while listening. Stop it
        // first, then wait for its explicit input handoff before creating a
        // speaker stream. Latest expression sound wins while that happens.
        _wake_word.stop();
        _pending_sound = sound;
    }
}

void AppPetBase::dispatchPendingAudio(uint32_t now_ms)
{
    using pet::audio::SpeechGateState;
    auto& speech = pet::audio::petSpeechGate;
    if (speech.state() == SpeechGateState::Requested) {
        // Stop local producers and wait for their asynchronous codec handoff.
        _wake_word.stop();
        _pending_sound = nullptr;
        pet::audio::PetAudioPlayer::pause();
        _wake_word_resume_ms = now_ms + kWakeWordCooldownMs;
        if (!_poc_server_pending && !pet::hardware::pocServerSessionActive() &&
            !pet::hardware::pocAudioSessionActive() && !_wake_word.inputActive() &&
            !pet::wake::PetWakeSound::playing() && pet::audio::PetAudioPlayer::quiescent())
            static_cast<void>(speech.ready());
        return;
    }
    if (speech.busy()) return;
    pet::audio::PetAudioPlayer::resume();
    if (_wake_word.inputActive()) return;

    if (_wake_ack_pending) {
        _wake_ack_pending = false;
        _pending_sound = nullptr;
        pet::wake::PetWakeSound::playAcknowledgement();
        _wake_word_resume_ms = now_ms + kWakeWordCooldownMs;
        return;
    }

    if (pet::hardware::pocServerSessionActive()) return;
    if (_poc_server_pending) {
        if (pet::wake::PetWakeSound::playing()) return;
        _poc_server_pending = false;
        if (!pet::hardware::startPocServerHandshake())
            mclog::tagWarn(kTag, "PoC server session unavailable (offline or busy)");
        return;
    }

    if (_pending_sound != nullptr) {
        const pet::audio::SoundProgram* sound = _pending_sound;
        _pending_sound = nullptr;
        if (!pet::audio::PetAudioPlayer::play(*sound)) {
            mclog::tagError(kTag, "pet sound player rejected behaviour sound");
        }
        _wake_word_resume_ms = now_ms + kWakeWordCooldownMs;
        return;
    }

    if (_wake_word_resume_ms != 0 && static_cast<int32_t>(now_ms - _wake_word_resume_ms) >= 0 &&
        !pet::audio::PetAudioPlayer::playing()) {
        _wake_word_resume_ms = 0;
#if !CONFIG_PET_BASELINE_NO_WAKE
        if (!_wake_word.start()) {
            mclog::tagError(kTag, "WakeNet service failed to resume");
        }
#endif
    }
}

void AppPetBase::updateLights(uint32_t now_ms)
{
    const pet::behaviour::PetLightOutput output =
        _lights.advance(now_ms, _servo_power_enabled, PetHardware::headMoving(), PetHardware::headYaw(),
                        pet::hardware::pocAudioSessionActive());
    if (output.changed) PetHardware::setStatusLights(output.left_rgb, output.right_rgb);
}

void AppPetBase::onClose()
{
    pet::behaviour::petReportedState.store(pet::behaviour::PetReportedState::Unknown, std::memory_order_release);
    mclog::tagInfo(kTag, "close Project Kiwi app");
    _accept_expressions.store(false, std::memory_order_release);
    pet::behaviour::petProcessingCuePending.store(false, std::memory_order_release);
    _has_pending_command_result = false;
    pet::behaviour::PetExpressionRequest ignored;
    static_cast<void>(_expression_mailbox.take(ignored));

    _poc_server_pending = false;
    pet::hardware::stopPocServerSession();
    _wake_word.stop();

    // Sleep dimming is a temporary behaviour override, never a user setting.
    // Restore it before removing the UI that owns the face behaviour.
    applyBehaviourOutput(_behaviour.shutdown(), PetHardware::millis());
    pet::audio::PetAudioPlayer::stop();

    PetHardware::DisplayLock lock;
    _face_presenter.reset();
    _panel.reset();
}
