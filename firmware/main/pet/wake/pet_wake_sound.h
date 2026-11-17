/* SPDX-License-Identifier: MIT */
#pragma once

namespace pet::wake {

/** Plays the original XiaoZhi popup acknowledgement without starting its runtime. */
class PetWakeSound {
public:
    PetWakeSound() = delete;

    /** Coalesces requests while the acknowledgement is already playing. */
    static void playAcknowledgement();
    [[nodiscard]] static bool playing();
};

}  // namespace pet::wake
