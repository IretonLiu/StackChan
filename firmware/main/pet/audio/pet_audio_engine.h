/* SPDX-License-Identifier: MIT */
#pragma once

#include <cstddef>
#include <cstdint>

namespace pet::audio {

constexpr uint32_t kOutputSampleRateHz = 24000;
constexpr size_t kMaxProgramSegments   = 16;
constexpr uint32_t kUnityQ16           = 1u << 16;
constexpr uint16_t kUnityQ15           = 0x7fff;

enum class SoundSource : uint8_t {
    Clip,
    Sine,
    Square,
    Triangle,
    Noise,
};

/** An immutable signed-16-bit mono PCM clip compiled into the firmware. */
struct SoundClip {
    const int16_t* samples = nullptr;
    uint32_t sample_count  = 0;
    uint32_t sample_rate_hz = kOutputSampleRateHz;
};

/** Attack and release are expressed in output frames, not milliseconds. */
struct SoundEnvelope {
    uint32_t attack_frames  = 0;
    uint32_t release_frames = 0;
};

/**
 * A single source in a monophonic, sequential program.
 *
 * Oscillator segments require duration_frames > 0. A clip with a zero duration
 * runs until the source clip ends. The start/end values are Hz for generated
 * sources use Q16 Hz; clips use Q16 playback-rate multipliers.
 */
struct SoundSegment {
    SoundSource source = SoundSource::Sine;
    uint32_t duration_frames = 0;
    uint16_t gain_q15 = kUnityQ15;
    uint32_t start_value_q16 = 0;
    uint32_t end_value_q16 = 0;
    SoundEnvelope envelope{};
    const SoundClip* clip = nullptr;
    uint32_t noise_seed = 1;
};

struct SoundProgram {
    const SoundSegment* segments = nullptr;
    uint8_t segment_count = 0;
};

/** Bounded per-invocation controls used later by device and MCP commands. */
struct SoundRenderParameters {
    uint32_t pitch_q16 = kUnityQ16;
    uint16_t gain_q15 = kUnityQ15;
    uint32_t tempo_q16 = kUnityQ16;
};

/**
 * Allocation-free monophonic renderer. It intentionally has no FreeRTOS,
 * codec, WebSocket, or MCP dependency, so its output stays deterministic and
 * can be tested on the host. A platform-owned task will feed its blocks to the
 * audio codec in the integration branch.
 */
class PetAudioEngine {
public:
    bool start(const SoundProgram& program, const SoundRenderParameters& parameters = {});
    void stop();

    /** Fills exactly sample_count output samples, adding silence after completion. */
    void render(int16_t* output, size_t sample_count);

    [[nodiscard]] bool playing() const { return playing_; }
    [[nodiscard]] uint8_t segmentIndex() const { return segment_index_; }

    static bool validate(const SoundProgram& program, const SoundRenderParameters& parameters);

private:
    void beginSegment();
    void advanceSegment();
    [[nodiscard]] uint32_t segmentDurationFrames(const SoundSegment& segment) const;
    [[nodiscard]] uint16_t envelopeGainQ15(uint32_t duration_frames) const;
    [[nodiscard]] int16_t renderSourceSample(const SoundSegment& segment, uint32_t duration_frames);
    [[nodiscard]] uint32_t interpolatedValueQ16(const SoundSegment& segment, uint32_t duration_frames) const;

    const SoundProgram* program_ = nullptr;
    SoundRenderParameters parameters_{};
    uint8_t segment_index_ = 0;
    uint32_t frame_in_segment_ = 0;
    uint32_t oscillator_phase_ = 0;
    uint64_t clip_phase_q16_ = 0;
    uint32_t noise_state_ = 1;
    bool playing_ = false;
};

}  // namespace pet::audio
