/* SPDX-License-Identifier: MIT */
#include "pet_poc_server.h"
#include "pet_poc_wifi.h"
#include "pet_poc_audio_session.h"
#include <sdkconfig.h>

#if CONFIG_PET_POC_SERVER
#include <cJSON.h>
#include <esp_heap_caps.h>
#include <esp_log.h>
#include <esp_transport.h>
#include <esp_transport_ssl.h>
#include <esp_transport_ws.h>
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>
#include <atomic>
#include <cstdio>
#include <cstring>

namespace {
constexpr const char* kTag = "PetPocServer";
constexpr int kTimeoutMs = 8000;
std::atomic_bool s_running{false};
std::atomic_bool s_stop_requested{false};
std::atomic_bool s_capture_audio{false};
extern const uint8_t kCaStart[] asm("_binary_kiwi_poc_ca_pem_start");
extern const uint8_t kCaEnd[] asm("_binary_kiwi_poc_ca_pem_end");

void handshakeTask(void*)
{
    esp_transport_handle_t tls = esp_transport_ssl_init();
    esp_transport_handle_t ws = nullptr;
    if (!tls) {
        ESP_LOGE(kTag, "TLS transport allocation failed");
    } else {
        // Embedded TEXT includes a NUL; this API adds that terminator to the
        // supplied length internally, so exclude it here.
        esp_transport_ssl_set_cert_data(tls, reinterpret_cast<const char*>(kCaStart), kCaEnd - kCaStart - 1);
        ws = esp_transport_ws_init(tls);
        if (!ws) {
            ESP_LOGE(kTag, "WebSocket transport allocation failed");
        } else {
            char authorization[160]{};
            const int size = std::snprintf(authorization, sizeof(authorization), "Bearer %s", CONFIG_PET_POC_SERVER_TOKEN);
            if (size <= 7 || size >= static_cast<int>(sizeof(authorization)) ||
                std::strchr(CONFIG_PET_POC_SERVER_TOKEN, '\r') || std::strchr(CONFIG_PET_POC_SERVER_TOKEN, '\n') ||
                CONFIG_PET_POC_SERVER_HOST[0] == '\0') {
                ESP_LOGE(kTag, "Invalid server configuration");
            } else if (esp_transport_ws_set_auth(ws, authorization) != ESP_OK) {
                ESP_LOGE(kTag, "WebSocket authorization setup failed");
            } else {
                esp_transport_ws_set_path(ws, "/v1/pet");
                ESP_LOGI(kTag, "Connecting to configured WSS endpoint");
                if (esp_transport_connect(ws, CONFIG_PET_POC_SERVER_HOST, CONFIG_PET_POC_SERVER_PORT, kTimeoutMs) < 0) {
                    ESP_LOGE(kTag, "WSS connection or authentication failed (HTTP %d)",
                             esp_transport_ws_get_upgrade_request_status(ws));
                } else {
                    char payload[1024]{};
                    const int count = esp_transport_read(ws, payload, sizeof(payload) - 1, kTimeoutMs);
                    if (count <= 0 || esp_transport_ws_get_read_opcode(ws) != WS_TRANSPORT_OPCODES_TEXT ||
                        !esp_transport_ws_get_fin_flag(ws) || esp_transport_ws_get_read_payload_len(ws) != count) {
                        ESP_LOGE(kTag, "Invalid or incomplete server hello");
                    } else {
                        payload[count] = '\0';
                        const char* end = nullptr;
                        cJSON* message = cJSON_ParseWithOpts(payload, &end, true);
                        const cJSON* type = message ? cJSON_GetObjectItemCaseSensitive(message, "type") : nullptr;
                        const cJSON* device = message ? cJSON_GetObjectItemCaseSensitive(message, "device_id") : nullptr;
                        if (!cJSON_IsString(type) || std::strcmp(type->valuestring, "hello.ack") != 0 ||
                            !cJSON_IsString(device) || device->valuestring[0] == '\0') {
                            ESP_LOGE(kTag, "Server hello rejected");
                        } else {
                            ESP_LOGI(kTag, "Authenticated server hello received");
                            if (s_capture_audio.load(std::memory_order_acquire) &&
                                !pet::hardware::runPocAudioSession(ws, s_stop_requested)) {
                                ESP_LOGE(kTag, "Audio session failed");
                            }
                        }
                        cJSON_Delete(message);
                    }
                    esp_transport_close(ws);
                }
            }
            std::memset(authorization, 0, sizeof(authorization));
        }
    }
    if (ws) esp_transport_destroy(ws);
    if (tls) esp_transport_destroy(tls);
    ESP_LOGI(kTag, "Session task minimum free stack: %u bytes",
             static_cast<unsigned>(uxTaskGetStackHighWaterMark(nullptr)));
    s_running.store(false, std::memory_order_release);
    vTaskDeleteWithCaps(nullptr);
}
}  // namespace
#endif

namespace pet::hardware {
bool startPocServerHandshake(bool capture_audio)
{
#if CONFIG_PET_POC_SERVER
    if (!pocWifiConnected()) return false;
    bool expected = false;
    if (!s_running.compare_exchange_strong(expected, true)) return false;
    s_stop_requested.store(false, std::memory_order_release);
    s_capture_audio.store(capture_audio, std::memory_order_release);
    // Resampling, TLS and the codec open path run on this task. Keep its
    // stack in PSRAM and report its watermark for on-device validation.
    if (xTaskCreatePinnedToCoreWithCaps(handshakeTask, "pet_wss_test", 32768, nullptr, 3, nullptr,
                                        tskNO_AFFINITY, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT) != pdPASS) {
        s_running.store(false);
        return false;
    }
    return true;
#else
    (void)capture_audio;
    return false;
#endif
}

bool pocServerSessionActive()
{
#if CONFIG_PET_POC_SERVER
    return s_running.load(std::memory_order_acquire);
#else
    return false;
#endif
}

void stopPocServerSession()
{
#if CONFIG_PET_POC_SERVER
    s_stop_requested.store(true, std::memory_order_release);
#endif
}
}  // namespace pet::hardware
