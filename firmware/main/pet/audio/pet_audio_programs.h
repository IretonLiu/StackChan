/* SPDX-License-Identifier: MIT */
#pragma once

#include "pet_audio_engine.h"

#include <cstdint>

namespace pet::audio {

/** Built-in nonverbal sounds used by Pet Base while no agent control exists. */
enum class PetSoundId : uint8_t {
    Tap,
    Pet,
    Alert,
    Sleep,
    Wake,
};

const SoundProgram& builtInSound(PetSoundId id);

}  // namespace pet::audio
