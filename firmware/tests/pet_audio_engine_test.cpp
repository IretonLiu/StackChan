#include <pet/audio/pet_audio_engine.h>
#include <pet/audio/pet_audio_programs.h>

#include <array>
#include <cassert>
#include <cstdint>

using namespace pet::audio;

namespace {

constexpr uint32_t hzQ16(uint32_t hz)
{
    return hz * kUnityQ16;
}

void rejectsMalformedPrograms()
{
    PetAudioEngine engine;
    assert(!engine.start({}));

    const SoundSegment invalid_oscillator{SoundSource::Sine};
    assert(!engine.start({&invalid_oscillator, 1}));

    const SoundSegment invalid_clip{SoundSource::Clip};
    assert(!engine.start({&invalid_clip, 1}));
}

void rendersSequentialClipSegments()
{
    static const std::array<int16_t, 1> first{{1000}};
    static const std::array<int16_t, 1> second{{-2000}};
    static const SoundClip first_clip{first.data(), static_cast<uint32_t>(first.size()), kOutputSampleRateHz};
    static const SoundClip second_clip{second.data(), static_cast<uint32_t>(second.size()), kOutputSampleRateHz};
    static const std::array<SoundSegment, 2> segments{{
        {SoundSource::Clip, 0, kUnityQ15, kUnityQ16, 0, {}, &first_clip},
        {SoundSource::Clip, 0, kUnityQ15, kUnityQ16, 0, {}, &second_clip},
    }};

    PetAudioEngine engine;
    assert(engine.start({segments.data(), static_cast<uint8_t>(segments.size())}));
    std::array<int16_t, 3> output{};
    engine.render(output.data(), output.size());
    assert(output[0] == 1000);
    assert(output[1] == -2000);
    assert(output[2] == 0);
    assert(!engine.playing());
}

void interpolatesAndPitchesClips()
{
    static const std::array<int16_t, 4> samples{{0, 5000, 10000, 15000}};
    static const SoundClip clip{samples.data(), static_cast<uint32_t>(samples.size()), kOutputSampleRateHz};
    static const SoundSegment segment{SoundSource::Clip, 0, kUnityQ15, kUnityQ16, 0, {}, &clip};

    PetAudioEngine engine;
    assert(engine.start({&segment, 1}, {2 * kUnityQ16, kUnityQ15, kUnityQ16}));
    std::array<int16_t, 3> output{};
    engine.render(output.data(), output.size());
    assert(output[0] == 0);
    assert(output[1] == 10000);
    assert(output[2] == 0);
    assert(!engine.playing());
}

void rendersEnvelopeAndTempo()
{
    constexpr SoundSegment segment{
        SoundSource::Square, 4, kUnityQ15, hzQ16(6000), 0, {2, 1}, nullptr};

    PetAudioEngine engine;
    assert(engine.start({&segment, 1}, {kUnityQ16, kUnityQ15, 2 * kUnityQ16}));
    std::array<int16_t, 3> output{};
    engine.render(output.data(), output.size());
    // Tempo halves the segment length. The attack is scaled with it, and the
    // final release sample reaches silence without leaving a DC click.
    assert(output[0] > 15000);
    assert(output[1] == 0);
    assert(output[2] == 0);
    assert(!engine.playing());
}

void validatesBuiltInPrograms()
{
    for (uint8_t id = static_cast<uint8_t>(PetSoundId::Tap); id <= static_cast<uint8_t>(PetSoundId::Wake); ++id) {
        assert(PetAudioEngine::validate(builtInSound(static_cast<PetSoundId>(id)), {}));
    }
}

void rendersOscillatorPolarity()
{
    constexpr SoundSegment segment{SoundSource::Sine, 4, kUnityQ15, hzQ16(6000)};
    PetAudioEngine engine;
    assert(engine.start({&segment, 1}));
    std::array<int16_t, 4> output{};
    engine.render(output.data(), output.size());
    assert(output[0] > 30000);
    assert(output[1] > -100 && output[1] < 100);
    assert(output[2] < -30000);
    assert(output[3] > -100 && output[3] < 100);
}

}  // namespace

int main()
{
    rejectsMalformedPrograms();
    rendersSequentialClipSegments();
    interpolatesAndPitchesClips();
    rendersEnvelopeAndTempo();
    validatesBuiltInPrograms();
    rendersOscillatorPolarity();
}
