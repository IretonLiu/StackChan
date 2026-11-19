/* SPDX-License-Identifier: MIT */
#pragma once

namespace pet::hardware {

// Start persistent control if needed, optionally requesting an audio session.
// Returns false if disabled, offline, audio is already requested, or task creation failed.
[[nodiscard]] bool startPocServerHandshake(bool capture_audio = true);
[[nodiscard]] bool pocServerConnectionActive();
// True while an audio session is requested or running, not for idle presence.
[[nodiscard]] bool pocServerSessionActive();
void stopPocServerSession();

}  // namespace pet::hardware
