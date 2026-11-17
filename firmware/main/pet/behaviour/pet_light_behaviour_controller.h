/*
 * SPDX-License-Identifier: MIT
 */
#pragma once

#include "pet_face_behaviour_controller.h"

#include <cstdint>

namespace pet::behaviour {

struct PetLightOutput {
    bool changed       = false;
    uint32_t left_rgb  = 0;
    uint32_t right_rgb = 0;
};

/**
 * Pure LED policy layered over the pet behaviour state machine.
 *
 * Inputs describe hardware truth (servo power, movement, and yaw), while face
 * events establish short-lived emotional overrides. The app applies its
 * outputs through PetHardware; this class has no HAL or LED dependencies.
 */
class PetLightBehaviourController {
public:
    void initialize(uint32_t now_ms);
    void notifyBehaviourCommand(PetFaceAnimationCommand command, uint32_t now_ms);
    [[nodiscard]] PetLightOutput advance(uint32_t now_ms, bool servo_power_enabled, bool servo_moving,
                                         int16_t current_yaw, bool session_active = false);

private:
    enum class Override : uint8_t {
        None,
        Alert,
        Happy,
        Startled,
        Sleep,
        Wake,
    };

    [[nodiscard]] static uint32_t scale(uint32_t rgb, uint8_t amount);
    [[nodiscard]] static uint8_t pulse(uint32_t now_ms, uint32_t period_ms, uint8_t minimum, uint8_t maximum);
    [[nodiscard]] PetLightOutput emit(uint32_t left_rgb, uint32_t right_rgb);

    Override override_             = Override::None;
    uint32_t override_until_ms_    = 0;
    uint32_t next_update_ms_       = 0;
    int16_t previous_yaw_          = 0;
    bool yaw_valid_                = false;
    uint32_t last_left_rgb_        = 0;
    uint32_t last_right_rgb_       = 0;
    bool last_output_valid_        = false;
    bool session_active_           = false;
};

}  // namespace pet::behaviour
