/* SPDX-License-Identifier: MIT */
#pragma once
#include <atomic>
#include <esp_transport.h>

namespace pet::hardware {
// Called only after exclusive microphone ownership has been established.
[[nodiscard]] bool runPocAudioSession(esp_transport_handle_t websocket, const std::atomic_bool& stop_requested);
// True while the server session owns an enabled microphone.
[[nodiscard]] bool pocAudioSessionActive();
}
