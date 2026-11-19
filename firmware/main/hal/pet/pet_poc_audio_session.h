/* SPDX-License-Identifier: MIT */
#pragma once
#include <atomic>
#include <cstdint>
#include <esp_transport.h>

namespace pet::hardware {
// Owns the socket and command bridge until disconnect. Audio is started only
// after the app has handed off the microphone and requested a session.
[[nodiscard]] bool runPocPresence(esp_transport_handle_t websocket, const std::atomic_bool& stop_requested,
                                  std::atomic_bool& audio_requested, uint32_t protocol_version);
// True while the server session owns an enabled microphone.
[[nodiscard]] bool pocAudioSessionActive();
}
