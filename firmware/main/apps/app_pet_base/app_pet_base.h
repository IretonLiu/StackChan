/*
 * SPDX-License-Identifier: MIT
 */
#pragma once

#include <mooncake.h>
#include <lvgl.h>
#include <pet/behaviour/pet_face_behaviour_controller.h>
#include <pet/behaviour/pet_command_bridge.h>
#include <pet/behaviour/pet_light_behaviour_controller.h>
#include <pet/behaviour/water_animation.h>
#include <pet/face/face_drawing_mailbox.h>
#include <pet/face/lvgl_face_presenter.h>
#include <pet/preset/face_preset_evaluator.h>
#include <pet/preset/face_animation_engine.h>
#include <pet/face/glyph_paths.h>
#include <pet/wake/pet_wake_word_service.h>
#include <smooth_lvgl.hpp>
#include <uitk/short_namespace.hpp>
#include <atomic>
#include <cstdint>
#include <memory>

namespace pet::audio {
struct SoundProgram;
}

/**
 * The first custom-pet app.
 *
 * This intentionally contains no XiaoZhi types.  It proves the custom
 * firmware boot path while keeping the existing board bring-up underneath it.
 */
class AppPetBase : public mooncake::AppAbility {
public:
    AppPetBase();

    void onCreate() override;
    void onOpen() override;
    void onRunning() override;
    void onClose() override;

    // Thread-safe, non-blocking submission. Queued means only that the app
    // will evaluate the request; it does not mean the expression started.
    [[nodiscard]] pet::behaviour::PetExpressionSubmitResult submitExpression(
        const pet::behaviour::PetExpressionRequest& request);

private:
    static void onScreenTap(lv_event_t* event);
    static void onScreenLongPress(lv_event_t* event);
    void cancelWaterAnimation();
    void applyBehaviourOutput(const pet::behaviour::PetFaceBehaviourOutput& output, uint32_t now_ms);
    void updateLights(uint32_t now_ms);
    void dispatchPendingAudio(uint32_t now_ms);
    [[nodiscard]] bool speechSessionActive() const;
    [[nodiscard]] pet::behaviour::PetCommandStatus startExpression(
        const pet::behaviour::PetExpressionRequest& request, uint32_t now_ms);
    void processServerExpression(uint32_t now_ms);

    std::unique_ptr<uitk::lvgl_cpp::Container> _panel;
    pet::face::FaceDrawingMailbox _drawing_mailbox{};
    std::unique_ptr<pet::face::LvglFacePresenter> _face_presenter;
    const pet::preset::FacePresetDefinition* _preset = nullptr;
    pet::preset::FacePresetEvaluation _preset_evaluation{};
    pet::preset::FaceAnimationRuntime _animation_runtime{};
    pet::behaviour::PetFaceBehaviourController _behaviour{};
    pet::behaviour::PetExpressionMailbox _expression_mailbox{};
    std::atomic_bool _accept_expressions{false};
    pet::behaviour::PetCommand _pending_command_result{};
    pet::behaviour::PetCommandStatus _pending_command_status = pet::behaviour::PetCommandStatus::Invalid;
    bool _has_pending_command_result = false;
    pet::behaviour::PetLightBehaviourController _lights{};
    pet::wake::PetWakeWordService _wake_word{};
    std::atomic_bool _screen_tapped{false};
    std::atomic_bool _screen_long_pressed{false};
    std::atomic_bool _suppress_long_press_click{false};
    pet::behaviour::WaterAnimation _water_animation{};
    pet::face::FaceDrawing _preset_drawing{};
    struct FaceDiagnostics {
        uint32_t started_ms       = 0;
        uint32_t frames           = 0;
        uint32_t publishes        = 0;
        uint32_t dropped_publishes = 0;
        uint32_t builds           = 0;
        uint32_t tick_ms          = 0;
        uint32_t max_tick_ms      = 0;
        uint32_t failures         = 0;
        uint32_t evaluate_us      = 0;
        uint32_t advance_us       = 0;
        uint32_t build_us         = 0;
        uint32_t publish_us       = 0;
        uint32_t max_evaluate_us  = 0;
        uint32_t max_advance_us   = 0;
        uint32_t max_build_us     = 0;
        uint32_t max_publish_us   = 0;
    };
    FaceDiagnostics _face_diagnostics{};
    bool _poc_wifi_attempted = false;
    uint32_t _poc_server_retry_ms = 0;
    bool _poc_server_pending = false;
    uint32_t _last_stackchan_update_ms = 0;
    // Mirrors the behaviour controller's servo-power decision so light policy
    // never has to query an unreadable expander output state.
    bool _servo_power_enabled = false;
    uint32_t _last_face_update_ms      = 0;
    uint32_t _last_face_error_ms       = 0;
    uint32_t _wake_word_resume_ms      = 0;
    const pet::audio::SoundProgram* _pending_sound = nullptr;
    bool _wake_ack_pending             = false;
    bool _wake_fault_reported          = false;
    bool _pose_dirty                   = false;
};
