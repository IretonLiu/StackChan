/* SPDX-License-Identifier: MIT */
#include "pet_audio_engine.h"

#include <algorithm>
#include <limits>

namespace pet::audio {
namespace {

constexpr uint32_t kPhaseHalf = 0x80000000u;

uint32_t scaleQ16(uint32_t value, uint32_t scale)
{
    return static_cast<uint32_t>(std::min<uint64_t>(
        (static_cast<uint64_t>(value) * scale) >> 16, std::numeric_limits<uint32_t>::max()));
}

int16_t applyGain(int16_t sample, uint16_t gain_q15)
{
    return static_cast<int16_t>((static_cast<int32_t>(sample) * gain_q15) / kUnityQ15);
}

uint32_t tempoScaledFrames(uint32_t frames, uint32_t tempo_q16)
{
    if (frames == 0) return 0;
    return static_cast<uint32_t>(std::max<uint64_t>(1,
        (static_cast<uint64_t>(frames) * kUnityQ16 + tempo_q16 - 1) / tempo_q16));
}

int16_t triangleSample(uint32_t phase)
{
    const int32_t position = static_cast<int32_t>(phase >> 16);
    if (position < 16384) return static_cast<int16_t>(position * 2);
    if (position < 49152) return static_cast<int16_t>(65535 - position * 2);
    return static_cast<int16_t>(position * 2 - 131072);
}

// A compact parabolic sine approximation. It has exact zero crossings and
// peaks and avoids a large lookup table or floating-point work in the audio task.
int16_t sineSample(uint32_t phase)
{
    const int32_t triangle = triangleSample(phase);
    const int32_t magnitude = triangle < 0 ? -triangle : triangle;
    const int32_t correction = ((triangle * magnitude) / kUnityQ15) - triangle;
    return static_cast<int16_t>(triangle + ((correction * 7373) / kUnityQ15));
}

uint32_t xorshift32(uint32_t value)
{
    value ^= value << 13;
    value ^= value >> 17;
    value ^= value << 5;
    return value == 0 ? 1 : value;
}

}  // namespace

bool PetAudioEngine::validate(const SoundProgram& program, const SoundRenderParameters& parameters)
{
    if (program.segments == nullptr || program.segment_count == 0 || program.segment_count > kMaxProgramSegments ||
        parameters.pitch_q16 == 0 || parameters.tempo_q16 == 0) {
        return false;
    }

    for (uint8_t index = 0; index < program.segment_count; ++index) {
        const SoundSegment& segment = program.segments[index];
        if (segment.source == SoundSource::Clip) {
            if (segment.clip == nullptr || segment.clip->samples == nullptr || segment.clip->sample_count == 0 ||
                segment.clip->sample_rate_hz == 0) {
                return false;
            }
        } else if (segment.duration_frames == 0) {
            return false;
        }
        if (segment.duration_frames != 0 &&
            static_cast<uint64_t>(tempoScaledFrames(segment.envelope.attack_frames, parameters.tempo_q16)) +
                tempoScaledFrames(segment.envelope.release_frames, parameters.tempo_q16) >
                tempoScaledFrames(segment.duration_frames, parameters.tempo_q16)) {
            return false;
        }
    }
    return true;
}

bool PetAudioEngine::start(const SoundProgram& program, const SoundRenderParameters& parameters)
{
    stop();
    if (!validate(program, parameters)) return false;

    program_ = &program;
    parameters_ = parameters;
    playing_ = true;
    beginSegment();
    return true;
}

void PetAudioEngine::stop()
{
    program_ = nullptr;
    segment_index_ = 0;
    frame_in_segment_ = 0;
    oscillator_phase_ = 0;
    clip_phase_q16_ = 0;
    noise_state_ = 1;
    playing_ = false;
}

void PetAudioEngine::beginSegment()
{
    frame_in_segment_ = 0;
    oscillator_phase_ = 0;
    clip_phase_q16_ = 0;
    const SoundSegment& segment = program_->segments[segment_index_];
    noise_state_ = segment.noise_seed == 0 ? 1 : segment.noise_seed;
}

void PetAudioEngine::advanceSegment()
{
    ++segment_index_;
    if (segment_index_ >= program_->segment_count) {
        stop();
        return;
    }
    beginSegment();
}

uint32_t PetAudioEngine::interpolatedValueQ16(const SoundSegment& segment, uint32_t duration_frames) const
{
    uint32_t start = segment.start_value_q16;
    uint32_t end = segment.end_value_q16;
    if (segment.source == SoundSource::Clip) {
        if (start == 0) start = kUnityQ16;
        if (end == 0) end = start;
    } else if (end == 0) {
        end = start;
    }

    if (duration_frames <= 1 || start == end) return start;
    const int64_t delta = static_cast<int64_t>(end) - start;
    return static_cast<uint32_t>(static_cast<int64_t>(start) +
                                 (delta * frame_in_segment_) / (duration_frames - 1));
}

uint32_t PetAudioEngine::segmentDurationFrames(const SoundSegment& segment) const
{
    if (segment.duration_frames != 0) {
        return tempoScaledFrames(segment.duration_frames, parameters_.tempo_q16);
    }

    // A natural-duration PCM clip. Tempo alters clip playback speed in this
    // minimal engine; independent time-stretching is intentionally out of v1.
    const uint32_t playback = scaleQ16(
        scaleQ16(interpolatedValueQ16(segment, 1), parameters_.pitch_q16), parameters_.tempo_q16);
    const uint64_t phase_step = std::max<uint64_t>(1,
        ((static_cast<uint64_t>(segment.clip->sample_rate_hz) << 16) / kOutputSampleRateHz * playback) >> 16);
    const uint64_t source_phase = static_cast<uint64_t>(segment.clip->sample_count) << 16;
    return static_cast<uint32_t>(std::min<uint64_t>((source_phase + phase_step - 1) / phase_step,
                                                     std::numeric_limits<uint32_t>::max()));
}

uint16_t PetAudioEngine::envelopeGainQ15(uint32_t duration_frames) const
{
    const SoundSegment& segment = program_->segments[segment_index_];
    const uint32_t attack_frames = tempoScaledFrames(segment.envelope.attack_frames, parameters_.tempo_q16);
    const uint32_t release_frames = tempoScaledFrames(segment.envelope.release_frames, parameters_.tempo_q16);
    uint32_t gain = kUnityQ15;
    if (attack_frames != 0 && frame_in_segment_ < attack_frames) {
        gain = ((static_cast<uint64_t>(frame_in_segment_ + 1) * kUnityQ15) / attack_frames);
    }
    if (release_frames != 0) {
        const uint32_t remaining = duration_frames - frame_in_segment_;
        if (remaining <= release_frames) {
            gain = std::min<uint32_t>(gain,
                (static_cast<uint64_t>(remaining - 1) * kUnityQ15) / release_frames);
        }
    }
    return static_cast<uint16_t>(gain);
}

int16_t PetAudioEngine::renderSourceSample(const SoundSegment& segment, uint32_t duration_frames)
{
    uint32_t value = scaleQ16(interpolatedValueQ16(segment, duration_frames), parameters_.pitch_q16);
    if (segment.source == SoundSource::Clip) {
        value = scaleQ16(value, parameters_.tempo_q16);
        const uint64_t source_phase = static_cast<uint64_t>(segment.clip->sample_count) << 16;
        if (clip_phase_q16_ >= source_phase) return 0;

        const uint32_t index = static_cast<uint32_t>(clip_phase_q16_ >> 16);
        const uint16_t fraction = static_cast<uint16_t>(clip_phase_q16_ & 0xffffu);
        const uint32_t next_index = std::min<uint32_t>(index + 1, segment.clip->sample_count - 1);
        const int32_t a = segment.clip->samples[index];
        const int32_t b = segment.clip->samples[next_index];
        const int16_t sample = static_cast<int16_t>(a + ((b - a) * fraction) / kUnityQ16);

        const uint64_t base_step = (static_cast<uint64_t>(segment.clip->sample_rate_hz) << 16) / kOutputSampleRateHz;
        const uint32_t step = static_cast<uint32_t>(std::max<uint64_t>(1, (base_step * value) >> 16));
        clip_phase_q16_ += step;
        return sample;
    }

    const uint32_t phase_increment = static_cast<uint32_t>(
        (static_cast<uint64_t>(value) << 16) / kOutputSampleRateHz);
    oscillator_phase_ += phase_increment;
    switch (segment.source) {
        case SoundSource::Sine:
            return sineSample(oscillator_phase_);
        case SoundSource::Square:
            return (oscillator_phase_ < kPhaseHalf) ? kUnityQ15 : -kUnityQ15;
        case SoundSource::Triangle:
            return triangleSample(oscillator_phase_);
        case SoundSource::Noise:
            noise_state_ = xorshift32(noise_state_);
            return static_cast<int16_t>(noise_state_ >> 16);
        case SoundSource::Clip:
            break;
    }
    return 0;
}

void PetAudioEngine::render(int16_t* output, size_t sample_count)
{
    if (output == nullptr) return;

    for (size_t output_index = 0; output_index < sample_count; ++output_index) {
        output[output_index] = 0;
        while (playing_) {
            const SoundSegment& segment = program_->segments[segment_index_];
            const uint32_t duration_frames = segmentDurationFrames(segment);
            const bool clip_finished = segment.source == SoundSource::Clip &&
                clip_phase_q16_ >= (static_cast<uint64_t>(segment.clip->sample_count) << 16);
            if (frame_in_segment_ >= duration_frames || clip_finished) {
                advanceSegment();
                continue;
            }

            const int16_t source = renderSourceSample(segment, duration_frames);
            const int16_t segment_gain = applyGain(source, segment.gain_q15);
            output[output_index] = applyGain(applyGain(segment_gain, envelopeGainQ15(duration_frames)),
                                              parameters_.gain_q15);
            ++frame_in_segment_;
            break;
        }
    }
}

}  // namespace pet::audio
