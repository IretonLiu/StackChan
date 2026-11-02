/* SPDX-License-Identifier: MIT */
#include "pet_audio_programs.h"

namespace pet::audio {
namespace {

constexpr uint32_t hz(uint32_t value)
{
    return value * kUnityQ16;
}

constexpr uint32_t ms(uint32_t value)
{
    return (kOutputSampleRateHz * value) / 1000;
}

constexpr SoundEnvelope kShortEnvelope{ms(2), ms(8)};
constexpr SoundEnvelope kSoftEnvelope{ms(8), ms(35)};

// A gentle, short acknowledgement after the output path has been verified.
constexpr SoundSegment kTapSegments[] = {
    {SoundSource::Sine, ms(140), 8000, hz(700), hz(950), kShortEnvelope},
};
constexpr SoundProgram kTap{kTapSegments, 1};

constexpr SoundSegment kPetSegments[] = {
    {SoundSource::Square, ms(35), 10000, hz(760), hz(980), kShortEnvelope},
    {SoundSource::Sine, ms(65), 17000, hz(1260), hz(1640), kShortEnvelope},
};
constexpr SoundProgram kPet{kPetSegments, 2};

constexpr SoundSegment kAlertSegments[] = {
    {SoundSource::Noise, ms(30), 8000, 0, 0, kShortEnvelope, nullptr, 0x4B495749},
    {SoundSource::Square, ms(70), 16000, hz(180), hz(110), kShortEnvelope},
    {SoundSource::Noise, ms(25), 7000, 0, 0, kShortEnvelope, nullptr, 0xA11E47},
};
constexpr SoundProgram kAlert{kAlertSegments, 3};

constexpr SoundSegment kSleepSegments[] = {
    {SoundSource::Sine, ms(230), 10000, hz(620), hz(210), kSoftEnvelope},
};
constexpr SoundProgram kSleep{kSleepSegments, 1};

constexpr SoundSegment kWakeSegments[] = {
    {SoundSource::Triangle, ms(80), 13000, hz(280), hz(780), kShortEnvelope},
    {SoundSource::Sine, ms(120), 18500, hz(1050), hz(1650), kSoftEnvelope},
};
constexpr SoundProgram kWake{kWakeSegments, 2};

}  // namespace

const SoundProgram& builtInSound(PetSoundId id)
{
    switch (id) {
        case PetSoundId::Tap:
            return kTap;
        case PetSoundId::Pet:
            return kPet;
        case PetSoundId::Alert:
            return kAlert;
        case PetSoundId::Sleep:
            return kSleep;
        case PetSoundId::Wake:
            return kWake;
    }
    return kTap;
}

}  // namespace pet::audio
