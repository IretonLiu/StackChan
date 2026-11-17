/* SPDX-License-Identifier: MIT */
#include "pet_poc_audio_session.h"
#include <sdkconfig.h>

#if CONFIG_PET_POC_SERVER
#include "pet_hardware.h"
#include <cJSON.h>
#include <esp_ae_rate_cvt.h>
#include <esp_log.h>
#include <esp_timer.h>
#include <esp_transport_ws.h>
#include <array>
#include <cstring>

namespace pet::hardware {
namespace {
constexpr const char* kTag = "PetPocAudio";
constexpr size_t kSourceFrames = 240;  // 10 ms at 24 kHz
constexpr size_t kMaxResampled = 512;
constexpr size_t kPcmSamples = 960;    // 60 ms at 16 kHz
constexpr int kNetworkTimeoutMs = 3000;
constexpr uint32_t kServerWatchdogMs = 15000;
std::atomic_bool s_microphone_active{false};
std::array<int16_t, kSourceFrames * 2> source{};
std::array<int16_t, kMaxResampled * 2> converted{};
std::array<int16_t, kPcmSamples> pcm{};

uint32_t millis() { return static_cast<uint32_t>(esp_timer_get_time() / 1000); }

bool sendStart(esp_transport_handle_t ws)
{
    // ESP-IDF masks outbound payloads in place, so literals cannot be sent directly.
    char start[] = "{\"type\":\"stream.start\"}";
    constexpr int size = sizeof(start) - 1;
    return esp_transport_ws_send_raw(ws, static_cast<ws_transport_opcodes_t>(
        WS_TRANSPORT_OPCODES_TEXT | WS_TRANSPORT_OPCODES_FIN), start, size, kNetworkTimeoutMs) == size;
}

enum class Incoming { Continue, Closed, Error };
Incoming receiveMessage(esp_transport_handle_t ws, uint32_t& last_server_ms)
{
    char payload[1024]{};
    const int count = esp_transport_read(ws, payload, sizeof(payload) - 1, 1000);
    if (count < 0) return Incoming::Error;
    if (count == 0) return Incoming::Continue;  // WebSocket ping/pong or timeout.
    if (esp_transport_ws_get_read_opcode(ws) != WS_TRANSPORT_OPCODES_TEXT ||
        !esp_transport_ws_get_fin_flag(ws) || esp_transport_ws_get_read_payload_len(ws) != count) {
        return Incoming::Error;
    }
    payload[count] = '\0';
    const char* end = nullptr;
    cJSON* message = cJSON_ParseWithOpts(payload, &end, true);
    const cJSON* type = message ? cJSON_GetObjectItemCaseSensitive(message, "type") : nullptr;
    Incoming result = Incoming::Error;
    if (cJSON_IsString(type)) {
        if (std::strcmp(type->valuestring, "session.end") == 0) {
            result = Incoming::Closed;
        } else if (std::strcmp(type->valuestring, "session.heartbeat") == 0 ||
                   std::strcmp(type->valuestring, "stream.ready") == 0 ||
                   std::strcmp(type->valuestring, "turn.empty") == 0) {
            result = Incoming::Continue;
            last_server_ms = millis();
        } else if (std::strcmp(type->valuestring, "pet.reaction") == 0) {
            // Reaction routing is not implemented yet; no spoken reply.
            ESP_LOGI(kTag, "Server reaction received (not yet applied)");
            result = Incoming::Continue;
            last_server_ms = millis();
        }
    }
    cJSON_Delete(message);
    return result;
}
}  // namespace

bool runPocAudioSession(esp_transport_handle_t ws, const std::atomic_bool& stop_requested)
{
    if (PetHardware::audioInputSampleRate() != 24000 || PetHardware::audioInputChannels() != 2 ||
        !PetHardware::audioInputHasReference()) {
        ESP_LOGE(kTag, "unsupported microphone format");
        return false;
    }
    esp_ae_rate_cvt_cfg_t config = {
        .src_rate = 24000, .dest_rate = 16000, .channel = 2, .bits_per_sample = ESP_AE_BIT16,
        .complexity = 2, .perf_type = ESP_AE_RATE_CVT_PERF_TYPE_SPEED,
    };
    esp_ae_rate_cvt_handle_t converter = nullptr;
    if (esp_ae_rate_cvt_open(&config, &converter) != ESP_AE_ERR_OK || converter == nullptr) {
        ESP_LOGE(kTag, "resampler initialization failed");
        return false;
    }
    uint32_t capacity = 0;
    if (esp_ae_rate_cvt_get_max_out_sample_num(converter, kSourceFrames, &capacity) != ESP_AE_ERR_OK ||
        capacity == 0 || capacity > kMaxResampled) {
        ESP_LOGE(kTag, "invalid resampler capacity");
        esp_ae_rate_cvt_close(converter);
        return false;
    }
    if (!sendStart(ws)) {
        ESP_LOGE(kTag, "stream start failed");
        esp_ae_rate_cvt_close(converter);
        return false;
    }
    if (!PetHardware::setAudioInputEnabled(true)) {
        ESP_LOGE(kTag, "cannot open microphone");
        esp_ae_rate_cvt_close(converter);
        return false;
    }
    s_microphone_active.store(true, std::memory_order_release);
    bool success = true;
    size_t buffered = 0;
    uint32_t last_server_ms = millis();
    ESP_LOGI(kTag, "Streaming PCM; server owns VAD and silence timeout");
    while (!stop_requested.load(std::memory_order_acquire)) {
        if (static_cast<uint32_t>(millis() - last_server_ms) >= kServerWatchdogMs) {
            ESP_LOGE(kTag, "server heartbeat timed out");
            success = false;
            break;
        }
        const int ready = esp_transport_poll_read(ws, 0);
        if (ready < 0) { success = false; break; }
        if (ready > 0) {
            const Incoming incoming = receiveMessage(ws, last_server_ms);
            if (incoming == Incoming::Closed) {
                ESP_LOGI(kTag, "Server ended session");
                break;
            }
            if (incoming == Incoming::Error) {
                ESP_LOGE(kTag, "invalid server message or disconnect");
                success = false;
                break;
            }
        }
        if (!PetHardware::readAudioSamples(source.data(), source.size())) {
            ESP_LOGE(kTag, "microphone read failed");
            success = false;
            break;
        }
        uint32_t output_frames = capacity;
        if (esp_ae_rate_cvt_process(converter, reinterpret_cast<esp_ae_sample_t>(source.data()), kSourceFrames,
                                    reinterpret_cast<esp_ae_sample_t>(converted.data()), &output_frames) != ESP_AE_ERR_OK ||
            output_frames > capacity) {
            ESP_LOGE(kTag, "resampling failed");
            success = false;
            break;
        }
        for (uint32_t i = 0; i < output_frames; ++i) {
            pcm[buffered++] = converted[i * 2];  // MR: microphone, not echo reference.
            if (buffered != pcm.size()) continue;
            constexpr int bytes = kPcmSamples * sizeof(int16_t);
            if (esp_transport_ws_send_raw(ws, static_cast<ws_transport_opcodes_t>(
                    WS_TRANSPORT_OPCODES_BINARY | WS_TRANSPORT_OPCODES_FIN),
                    reinterpret_cast<char*>(pcm.data()), bytes, kNetworkTimeoutMs) != bytes) {
                ESP_LOGE(kTag, "PCM send failed");
                success = false;
                goto finished;
            }
            buffered = 0;
        }
    }
finished:
    if (!PetHardware::setAudioInputEnabled(false)) {
        ESP_LOGE(kTag, "cannot release microphone");
        success = false;
        // Keep the indicator on if microphone release failed.
    } else {
        s_microphone_active.store(false, std::memory_order_release);
    }
    esp_ae_rate_cvt_close(converter);
    ESP_LOGI(kTag, "Streaming stopped");
    return success;
}
bool pocAudioSessionActive()
{
    return s_microphone_active.load(std::memory_order_acquire);
}
}  // namespace pet::hardware
#else
namespace pet::hardware {
bool runPocAudioSession(esp_transport_handle_t, const std::atomic_bool&) { return false; }
bool pocAudioSessionActive() { return false; }
}
#endif
