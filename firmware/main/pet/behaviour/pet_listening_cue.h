/* SPDX-License-Identifier: MIT */
#pragma once

#include <atomic>

namespace pet::behaviour {
// Replaceable, non-semantic cue. The app consumes it only while audio is active.
inline std::atomic_bool petProcessingCuePending{false};
}  // namespace pet::behaviour
