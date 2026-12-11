/* SPDX-License-Identifier: MIT */
#pragma once

#include "pet_audio_engine.h"

namespace pet::audio {

/**
 * Single-owner asynchronous codec adapter for PetAudioEngine.
 *
 * Programs must have static lifetime. Calls replace a pending or active program
 * rather than accumulating an unbounded sound queue.
 */
class PetAudioPlayer {
public:
    static bool play(const SoundProgram& program, const SoundRenderParameters& parameters = {});
    static void stop();
    // Reserve the speaker for another owner and asynchronously stop local
    // playback. Wait for quiescent() before enabling the other output path.
    static void pause();
    static void resume();
    [[nodiscard]] static bool quiescent();
    [[nodiscard]] static bool playing();

private:
    PetAudioPlayer() = delete;
};

}  // namespace pet::audio
