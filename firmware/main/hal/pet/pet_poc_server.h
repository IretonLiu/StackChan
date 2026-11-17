/* SPDX-License-Identifier: MIT */
#pragma once

namespace pet::hardware {

// Start one asynchronous, wake-triggered PoC handshake. Returns false if
// disabled, offline, already running, or task creation failed.
[[nodiscard]] bool startPocServerHandshake(bool capture_audio = true);
[[nodiscard]] bool pocServerSessionActive();
void stopPocServerSession();

}  // namespace pet::hardware
