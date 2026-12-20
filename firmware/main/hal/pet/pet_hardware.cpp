/*
 * SPDX-License-Identifier: MIT
 */
#include "pet_hardware.h"
#include "pet_hardware_policy.h"
#include "pet_servo_power_policy.h"
#include "pet_poc_wifi.h"
#include <sdkconfig.h>

#include <audio/audio_codec.h>
#include <board.h>
#include <hal/hal.h>
#include <hal/board/hal_bridge.h>
#include <stackchan/stackchan.h>
#include <audio/audio_codec.h>
#include <board.h>

#include <atomic>

namespace {

std::atomic_uint8_t s_head_interactions{0};
std::atomic_bool s_shake{false};
bool s_input_bridge_installed = false;
bool s_servo_power_armed = false;

constexpr uint8_t interactionMask(PetHeadInteraction interaction)
{
    return static_cast<uint8_t>(1u << static_cast<uint8_t>(interaction));
}

void installInputBridge()
{
    if (s_input_bridge_installed) {
        return;
    }
    s_input_bridge_installed = true;
    GetHAL().onHeadPetGesture.connect([](HeadPetGesture gesture) {
        PetHeadInteraction interaction = PetHeadInteraction::Press;
        switch (gesture) {
            case HeadPetGesture::Press:
                interaction = PetHeadInteraction::Press;
                break;
            case HeadPetGesture::SwipeForward:
                interaction = PetHeadInteraction::SwipeForward;
                break;
            case HeadPetGesture::SwipeBackward:
                interaction = PetHeadInteraction::SwipeBackward;
                break;
            case HeadPetGesture::Release:
                interaction = PetHeadInteraction::Release;
                break;
            case HeadPetGesture::None:
                return;
        }
        s_head_interactions.fetch_or(interactionMask(interaction), std::memory_order_release);
    });
    GetHAL().onImuMotionEvent.connect([](ImuMotionEvent event) {
        if (event == ImuMotionEvent::Shake) {
            s_shake.store(true, std::memory_order_release);
        }
    });
}

class StackChanServoPowerPort final : public PetServoPowerPort {
public:
    void setRail(bool enabled) override { GetHAL().setServoPowerEnabled(enabled); }
    void waitForServoBoot() override { GetHAL().delay(700); }
    bool setBothTorque(bool enabled) override
    {
        // Try torque-off during power-up; servos may need time before their
        // UART is ready. Torque-on is never blindly retried.
        const int attempts = enabled ? 1 : 8;
        for (int attempt=0; attempt<attempts; ++attempt) {
            if (GetStackChan().motion().setBothTorqueVerified(enabled)) return true;
            if (attempt+1<attempts) GetHAL().delay(50);
        }
        return false;
    }
    bool stageBothCurrentPositions() override
    {
        // The servo rail can rise before both UART responders are ready. Retry
        // reads/staging briefly without ever substituting a fallback position.
        for (int attempt=0; attempt<5; ++attempt) {
            if (GetStackChan().motion().stageBothPresentPositions()) return true;
            GetHAL().delay(50);
        }
        return false;
    }
};

class StackChanSafeIdlePort final : public PetSafeIdlePort {
public:
    void setServoPowerEnabled(bool enabled) override
    {
        GetHAL().setServoPowerEnabled(enabled);
    }

    void setStatusLights(uint32_t rgb) override
    {
        GetStackChan().leftNeonLight().setColor(rgb);
        GetStackChan().rightNeonLight().setColor(rgb);
    }
};

}  // namespace

bool PetHardware::batteryLevel(int& percent)
{
    bool charging = false;
    bool discharging = false;
    return Board::GetInstance().GetBatteryLevel(percent, charging, discharging);
}

PetWifiStatus PetHardware::wifiStatus()
{
#if CONFIG_PET_POC_WIFI
    return pet::hardware::pocWifiConnected() ? PetWifiStatus::Connected : PetWifiStatus::Disconnected;
#else
    return PetWifiStatus::Unknown;
#endif
}

void PetHardware::initialize()
{
    GetHAL().init();
    installInputBridge();
}

void PetHardware::delay(uint32_t milliseconds)
{
    GetHAL().delay(milliseconds);
}

uint32_t PetHardware::millis()
{
    return GetHAL().millis();
}

void PetHardware::feedWatchdog()
{
    GetHAL().feedTheDog();
}

void PetHardware::enterSafeIdle(uint32_t status_light_rgb)
{
    s_servo_power_armed = false;
    StackChanSafeIdlePort port;
    PetHardwarePolicy::establishSafeIdle(port, status_light_rgb);
}

void PetHardware::update()
{
    // An unpowered servo cannot reply; avoid repeated UART timeouts while
    // keeping LEDs and other non-motion components responsive.
    GetStackChan().update(s_servo_power_armed);
}

bool PetHardware::consumeHeadInteraction(PetHeadInteraction interaction)
{
    const uint8_t mask = interactionMask(interaction);
    const uint8_t previous = s_head_interactions.fetch_and(static_cast<uint8_t>(~mask), std::memory_order_acq_rel);
    return (previous & mask) != 0;
}

bool PetHardware::consumeShake()
{
    return s_shake.exchange(false, std::memory_order_acq_rel);
}

void PetHardware::setHeadPose(int16_t yaw, int16_t pitch, uint16_t speed)
{
    if (!s_servo_power_armed) return;
    GetStackChan().motion().moveWithSpeed(yaw, pitch, speed);
}

bool PetHardware::setServoPowerEnabled(bool enabled)
{
    if (!enabled) {
        s_servo_power_armed = false;
        GetHAL().setServoPowerEnabled(false);
        return true;
    }
    if (s_servo_power_armed) return true;
    StackChanServoPowerPort port;
    s_servo_power_armed = PetServoPowerPolicy::arm(port);
    return s_servo_power_armed;
}

bool PetHardware::headMoving()
{
    return s_servo_power_armed && GetStackChan().motion().isMoving();
}

int16_t PetHardware::headYaw()
{
    return s_servo_power_armed ? static_cast<int16_t>(GetStackChan().motion().getCurrentYawAngle()) : 0;
}

void PetHardware::setStatusLights(uint32_t left_rgb, uint32_t right_rgb)
{
    GetStackChan().leftNeonLight().setColor(left_rgb);
    GetStackChan().rightNeonLight().setColor(right_rgb);
}

void PetHardware::setDisplayBrightness(uint8_t brightness)
{
    GetHAL().setBackLightBrightness(brightness, false);
}

uint8_t PetHardware::displayBrightness()
{
    return GetHAL().getBackLightBrightness();
}

uint32_t PetHardware::audioInputSampleRate()
{
    return static_cast<uint32_t>(Board::GetInstance().GetAudioCodec()->input_sample_rate());
}

uint8_t PetHardware::audioInputChannels()
{
    return static_cast<uint8_t>(Board::GetInstance().GetAudioCodec()->input_channels());
}

bool PetHardware::audioInputHasReference()
{
    return Board::GetInstance().GetAudioCodec()->input_reference();
}

bool PetHardware::setAudioInputEnabled(bool enabled)
{
    auto* codec = Board::GetInstance().GetAudioCodec();
    codec->EnableInput(enabled);
    return codec->input_enabled() == enabled;
}

bool PetHardware::readAudioSamples(int16_t* samples, size_t sample_count)
{
    return Board::GetInstance().GetAudioCodec()->InputData(samples, sample_count);
}

bool PetHardware::setAudioOutputEnabled(bool enabled)
{
    auto* codec = Board::GetInstance().GetAudioCodec();
    codec->EnableOutput(enabled);
    return codec->output_enabled() == enabled;
}

bool PetHardware::writeAudioSamples(const int16_t* samples, size_t sample_count)
{
    return Board::GetInstance().GetAudioCodec()->OutputData(samples, sample_count);
}

bool PetHardware::drainAudioOutput()
{
    return hal_bridge::board_drain_speaker_output();
}

PetHardware::DisplayLock::DisplayLock()
{
    GetHAL().lvglLock();
}

PetHardware::DisplayLock::~DisplayLock()
{
    GetHAL().lvglUnlock();
}
