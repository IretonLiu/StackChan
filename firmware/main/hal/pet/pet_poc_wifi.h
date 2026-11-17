/* SPDX-License-Identifier: MIT */
#pragma once

#include <esp_err.h>

namespace pet::hardware {

// Development-only Wi-Fi bootstrap. Does not block for association and is
// disabled unless explicitly configured at build time.
[[nodiscard]] esp_err_t startPocWifi();
[[nodiscard]] bool pocWifiConnected();

}  // namespace pet::hardware
