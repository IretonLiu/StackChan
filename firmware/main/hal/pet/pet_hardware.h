/*
 * SPDX-License-Identifier: MIT
 */
#pragma once

#include <cstddef>
#include <cstdint>

/**
 * Pet-owned gateway to physical hardware.
 *
 * Pet apps and future optional integrations must use this API rather than
 * accessing Hal, StackChan, or the inherited XiaoZhi Board singleton.  The
 * implementation is deliberately small while the existing board bring-up is
 * retained behind it.
 */
enum class PetHeadInteraction : uint8_t {
    Press,
    SwipeForward,
    SwipeBackward,
    Release,
};

enum class PetWifiStatus : uint8_t { Unknown, Connected, Disconnected };

class PetHardware {
public:
    PetHardware() = delete;

    static void initialize();
    static void delay(uint32_t milliseconds);
    static uint32_t millis();
    static void feedWatchdog();

    // Establish the non-actuating Pet Base startup posture.
    static void enterSafeIdle(uint32_t status_light_rgb);

    // Advance pet-owned visual effects. This does not authorize servo motion.
    static void update();

    // Consume events from the retained board touch/IMU detectors. Pet apps do
    // not access inherited Hal signals directly. Individual flags are retained
    // so press, stroke direction, and release cannot be collapsed into one
    // lossy "petted" signal.
    static bool consumeHeadInteraction(PetHeadInteraction interaction);
    static bool consumeShake();

    // Pet behaviour is the only application-level source of servo movement.
    // Angles are the board motion subsystem's tenths-of-a-degree units.
    static void setHeadPose(int16_t yaw, int16_t pitch, uint16_t speed);
    // Enabling verifies a torque-off, current-position hold before arming.
    // A failed handshake removes rail power and returns false.
    [[nodiscard]] static bool setServoPowerEnabled(bool enabled);

    // Read-only mirror of the physical head so LED feedback can follow real
    // motion instead of guessing from command timers.
    static bool headMoving();
    static int16_t headYaw();

    // Status LEDs. Left and right rings are driven independently so motion
    // can indicate direction while emotional states stay symmetric.
    static void setStatusLights(uint32_t left_rgb, uint32_t right_rgb);

    // Cached board reading. False means unavailable; never invent 100%.
    static bool batteryLevel(int& percent);
    static PetWifiStatus wifiStatus();

    // Temporary face-state brightness changes never persist user settings.
    static void setDisplayBrightness(uint8_t brightness);
    static uint8_t displayBrightness();

    // Audio output is owned by pet services such as the procedural sound
    // player; pet policy never accesses the inherited Board singleton.
    // Pet-owned audio gateway. Wake-word and cue services must not access the
    // retained Board singleton directly. Samples are interleaved signed 16-bit
    // PCM; the input format is the board's microphone/reference format.
    static uint32_t audioInputSampleRate();
    static uint8_t audioInputChannels();
    static bool audioInputHasReference();
    [[nodiscard]] static bool setAudioInputEnabled(bool enabled);
    static bool readAudioSamples(int16_t* samples, size_t sample_count);
    static bool setAudioOutputEnabled(bool enabled);
    static bool writeAudioSamples(const int16_t* samples, size_t sample_count);
    [[nodiscard]] static bool drainAudioOutput();

    class DisplayLock {
    public:
        DisplayLock();
        ~DisplayLock();

        DisplayLock(const DisplayLock&)            = delete;
        DisplayLock& operator=(const DisplayLock&) = delete;
    };
};
