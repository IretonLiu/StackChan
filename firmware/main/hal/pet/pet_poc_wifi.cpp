/* SPDX-License-Identifier: MIT */
#include "pet_poc_wifi.h"
#include "pet_wifi_retry_policy.h"

#include <sdkconfig.h>

#if CONFIG_PET_POC_WIFI
#include <esp_event.h>
#include <esp_log.h>
#include <esp_netif.h>
#include <esp_timer.h>
#include <esp_wifi.h>
#include <atomic>
#include <cstring>

namespace {
constexpr const char* kTag = "PetPocWifi";
std::atomic_bool s_connected{false};
std::atomic<uint32_t> s_retry_attempt{0};
esp_timer_handle_t s_retry_timer = nullptr;
bool s_started = false;

void scheduleReconnect()
{
    if (s_connected.load(std::memory_order_acquire)) return;
    const uint32_t attempt = s_retry_attempt.fetch_add(1, std::memory_order_relaxed);
    const uint32_t delay_ms = pet::hardware::wifiRetryDelayMs(attempt);
    const esp_err_t result = esp_timer_start_once(s_retry_timer, static_cast<uint64_t>(delay_ms) * 1000u);
    // A pending timer already guarantees another attempt; event and timer
    // callbacks can both request one during the same disconnect.
    if (result != ESP_OK && result != ESP_ERR_INVALID_STATE)
        ESP_LOGE(kTag, "cannot schedule Wi-Fi reconnect: %s", esp_err_to_name(result));
}

void reconnect(void*)
{
    if (s_connected.load(std::memory_order_acquire)) return;
    const esp_err_t result = esp_wifi_connect();
    if (result != ESP_OK) {
        ESP_LOGW(kTag, "Wi-Fi reconnect failed: %s", esp_err_to_name(result));
        scheduleReconnect();
    }
}

void onEvent(void*, esp_event_base_t base, int32_t id, void*)
{
    if (base == WIFI_EVENT && id == WIFI_EVENT_STA_START) {
        const esp_err_t result = esp_wifi_connect();
        if (result != ESP_OK) {
            ESP_LOGW(kTag, "initial association failed: %s", esp_err_to_name(result));
            scheduleReconnect();
        }
    } else if (base == WIFI_EVENT && id == WIFI_EVENT_STA_DISCONNECTED) {
        s_connected.store(false, std::memory_order_release);
        scheduleReconnect();
    } else if (base == IP_EVENT && id == IP_EVENT_STA_GOT_IP) {
        s_connected.store(true, std::memory_order_release);
        s_retry_attempt.store(0, std::memory_order_relaxed);
        const esp_err_t result = esp_timer_stop(s_retry_timer);
        if (result != ESP_OK && result != ESP_ERR_INVALID_STATE)
            ESP_LOGE(kTag, "cannot cancel Wi-Fi reconnect timer: %s", esp_err_to_name(result));
        ESP_LOGI(kTag, "Wi-Fi connected");
    }
}
}  // namespace
#endif

namespace pet::hardware {

esp_err_t startPocWifi()
{
#if CONFIG_PET_POC_WIFI
    if (s_started) return ESP_OK;
    constexpr char ssid[] = CONFIG_PET_POC_WIFI_SSID;
    constexpr char password[] = CONFIG_PET_POC_WIFI_PASSWORD;
    if (sizeof(ssid) <= 1 || sizeof(ssid) > sizeof(wifi_sta_config_t::ssid) ||
        sizeof(password) > sizeof(wifi_sta_config_t::password))
        return ESP_ERR_INVALID_ARG;

    esp_err_t result = esp_netif_init();
    if (result != ESP_OK && result != ESP_ERR_INVALID_STATE) return result;
    result = esp_event_loop_create_default();
    if (result != ESP_OK && result != ESP_ERR_INVALID_STATE) return result;
    if (esp_netif_create_default_wifi_sta() == nullptr) return ESP_ERR_NO_MEM;
    wifi_init_config_t init = WIFI_INIT_CONFIG_DEFAULT();
    if ((result = esp_wifi_init(&init)) != ESP_OK) return result;
    if ((result = esp_event_handler_register(WIFI_EVENT, ESP_EVENT_ANY_ID, onEvent, nullptr)) != ESP_OK) return result;
    if ((result = esp_event_handler_register(IP_EVENT, IP_EVENT_STA_GOT_IP, onEvent, nullptr)) != ESP_OK) return result;
    if ((result = esp_wifi_set_storage(WIFI_STORAGE_RAM)) != ESP_OK) return result;
    wifi_config_t config{};
    std::memcpy(config.sta.ssid, ssid, sizeof(ssid));
    std::memcpy(config.sta.password, password, sizeof(password));
    const esp_timer_create_args_t retry_timer_config = {
        .callback = reconnect,
        .arg = nullptr,
        .dispatch_method = ESP_TIMER_TASK,
        .name = "pet_wifi_retry",
        .skip_unhandled_events = true,
    };
    if ((result = esp_timer_create(&retry_timer_config, &s_retry_timer)) != ESP_OK) return result;
    if ((result = esp_wifi_set_mode(WIFI_MODE_STA)) != ESP_OK) return result;
    if ((result = esp_wifi_set_config(WIFI_IF_STA, &config)) != ESP_OK) return result;
    if ((result = esp_wifi_start()) != ESP_OK) return result;
    s_started = true;
    return ESP_OK;
#else
    return ESP_ERR_NOT_SUPPORTED;
#endif
}

bool pocWifiConnected()
{
#if CONFIG_PET_POC_WIFI
    return s_connected.load(std::memory_order_acquire);
#else
    return false;
#endif
}

}  // namespace pet::hardware
