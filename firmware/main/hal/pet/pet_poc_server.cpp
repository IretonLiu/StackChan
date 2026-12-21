/* SPDX-License-Identifier: MIT */
#include "pet_poc_server.h"
#include "pet_poc_wifi.h"
#include "pet_poc_audio_session.h"
#include "pet_mdns_discovery.h"
#include "pet_mdns_policy.h"
#include <pet/protocol/pet_intent_contract.generated.h>
#include <sdkconfig.h>

#if CONFIG_PET_POC_SERVER
#include <cJSON.h>
#include <esp_app_desc.h>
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
    // ESP-IDF's WebSocket transport can log the Authorization header at DEBUG.
    // Never allow that tag to disclose this device's bearer credential.
    esp_log_level_set("transport_ws", ESP_LOG_WARN);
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
            const char* endpoint = CONFIG_PET_POC_SERVER_HOST;
            bool endpoint_ready = endpoint[0] != '\0';
#if CONFIG_PET_POC_MDNS_DISCOVERY
            char discovered_address[16]{};
            bool discovery_failed = false;
            endpoint_ready = pet::hardware::validDiscoveryTlsName(CONFIG_PET_POC_SERVER_TLS_NAME);
            if (endpoint_ready) {
                // The expected TLS identity is provisioned independently; the
                // untrusted mDNS hostname is never used for verification.
                esp_transport_ssl_set_common_name(tls, CONFIG_PET_POC_SERVER_TLS_NAME);
                endpoint_ready = pet::hardware::discoverPhoneEndpoint(
                    discovered_address, sizeof(discovered_address), CONFIG_PET_POC_SERVER_PORT);
                discovery_failed = !endpoint_ready;
                endpoint = discovered_address;
            }
#endif
            if (size <= 7 || size >= static_cast<int>(sizeof(authorization)) ||
                std::strchr(CONFIG_PET_POC_SERVER_TOKEN, '\r') || std::strchr(CONFIG_PET_POC_SERVER_TOKEN, '\n')) {
                ESP_LOGE(kTag, "Invalid server configuration");
            } else if (!endpoint_ready) {
#if CONFIG_PET_POC_MDNS_DISCOVERY
                if (discovery_failed) {
                    ESP_LOGE(kTag, "No eligible phone endpoint discovered via mDNS");
                } else {
                    ESP_LOGE(kTag, "Invalid server TLS name configuration");
                }
#else
                ESP_LOGE(kTag, "Invalid server configuration");
#endif
            } else if (esp_transport_ws_set_auth(ws, authorization) != ESP_OK) {
                ESP_LOGE(kTag, "WebSocket authorization setup failed");
            } else {
                esp_transport_ws_set_path(ws, "/v1/pet");
                ESP_LOGI(kTag, "Connecting to configured WSS endpoint");
                if (esp_transport_connect(ws, endpoint, CONFIG_PET_POC_SERVER_PORT, kTimeoutMs) < 0) {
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
                            // Negotiate persistent control separately from audio.
                            const char* version = esp_app_get_description()->version;
                            bool valid_version = version != nullptr && version[0] != '\0';
                            for (const char* p = version; valid_version && *p; ++p) {
                                const char c = *p;
                                valid_version = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                                                (c >= '0' && c <= '9') || c == '_' || c == '.' ||
                                                c == '+' || c == '-';
                            }
                            char hello[256]{};
#if CONFIG_PET_POC_SPEECH_STREAM
                            constexpr const char* stream_capability = ",\"speech_stream_v1\"";
#else
                            constexpr const char* stream_capability = "";
#endif
                            const int hello_size = valid_version ? std::snprintf(hello, sizeof(hello),
                                "{\"type\":\"pet.hello\",\"fw_version\":\"%s\",\"protocol_versions\":[%lu],\"caps\":[\"express\",\"rest\",\"processing_cue\",\"express_sad_angry\",\"state_v1\",\"wake_v1\",\"speech_v1\"%s]}",
                                version, static_cast<unsigned long>(pet::protocol::kIntentVersion), stream_capability) : -1;
                            if (hello_size <= 0 || hello_size >= static_cast<int>(sizeof(hello)) ||
                                esp_transport_ws_send_raw(ws, static_cast<ws_transport_opcodes_t>(
                                    WS_TRANSPORT_OPCODES_TEXT | WS_TRANSPORT_OPCODES_FIN), hello, hello_size,
                                    kTimeoutMs) != hello_size) {
                                ESP_LOGE(kTag, "Cannot send device hello");
                            } else {
                                char reply[256]{};
                                const int reply_size = esp_transport_read(ws, reply, sizeof(reply) - 1, kTimeoutMs);
                                cJSON* ready = reply_size > 0 && esp_transport_ws_get_read_opcode(ws) == WS_TRANSPORT_OPCODES_TEXT &&
                                               esp_transport_ws_get_fin_flag(ws) && esp_transport_ws_get_read_payload_len(ws) == reply_size &&
                                               std::memchr(reply, '\0', reply_size) == nullptr
                                    ? cJSON_ParseWithOpts(reply, nullptr, true) : nullptr;
                                const cJSON* ready_type = ready ? cJSON_GetObjectItemCaseSensitive(ready, "type") : nullptr;
                                const cJSON* ready_version = ready ? cJSON_GetObjectItemCaseSensitive(ready, "version") : nullptr;
                                const bool accepted = cJSON_IsObject(ready) && cJSON_GetArraySize(ready) == 2 &&
                                                      cJSON_IsString(ready_type) &&
                                                      std::strcmp(ready_type->valuestring, "hello.ready") == 0 &&
                                                      cJSON_IsNumber(ready_version) &&
                                                      ready_version->valuedouble == pet::protocol::kIntentVersion;
                                cJSON_Delete(ready);
                                if (!accepted) ESP_LOGE(kTag, "Presence negotiation rejected");
                                else if (!pet::hardware::runPocPresence(ws, s_stop_requested, s_capture_audio))
                                    ESP_LOGE(kTag, "Presence connection failed");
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
    s_capture_audio.store(false, std::memory_order_release);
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
    if (!s_running.compare_exchange_strong(expected, true)) {
        if (!capture_audio) return true;
        return !s_capture_audio.exchange(true, std::memory_order_acq_rel);
    }
    s_stop_requested.store(false, std::memory_order_release);
    s_capture_audio.store(capture_audio, std::memory_order_release);
    // Resampling, TLS and the codec open path run on this task. Keep its
    // stack in PSRAM and report its watermark for on-device validation.
    if (xTaskCreatePinnedToCoreWithCaps(handshakeTask, "pet_wss_test", 32768, nullptr, 3, nullptr,
                                        tskNO_AFFINITY, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT) != pdPASS) {
        s_capture_audio.store(false, std::memory_order_release);
        s_running.store(false, std::memory_order_release);
        return false;
    }
    return true;
#else
    (void)capture_audio;
    return false;
#endif
}

bool pocServerConnectionActive()
{
#if CONFIG_PET_POC_SERVER
    return s_running.load(std::memory_order_acquire);
#else
    return false;
#endif
}

bool pocServerSessionActive()
{
#if CONFIG_PET_POC_SERVER
    return s_capture_audio.load(std::memory_order_acquire);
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
