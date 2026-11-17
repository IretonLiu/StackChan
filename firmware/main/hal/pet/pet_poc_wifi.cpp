/* SPDX-License-Identifier: MIT */
#include "pet_poc_wifi.h"

#include <sdkconfig.h>

#if CONFIG_PET_POC_WIFI
#include <esp_event.h>
#include <esp_log.h>
#include <esp_netif.h>
#include <esp_wifi.h>
#include <atomic>
#include <cstring>

namespace {
constexpr const char* kTag = "PetPocWifi";
constexpr unsigned kMaxRetries = 5;
std::atomic_bool s_connected{false};
unsigned s_retries = 0;
bool s_started = false;

void onEvent(void*, esp_event_base_t base, int32_t id, void*)
{
    if (base == WIFI_EVENT && id == WIFI_EVENT_STA_START) {
        const esp_err_t result = esp_wifi_connect();
        if (result != ESP_OK) ESP_LOGE(kTag, "initial association failed: %s", esp_err_to_name(result));
    } else if (base == WIFI_EVENT && id == WIFI_EVENT_STA_DISCONNECTED) {
        s_connected.store(false, std::memory_order_release);
        if (s_retries < kMaxRetries) {
            ++s_retries;
            const esp_err_t result = esp_wifi_connect();
            if (result != ESP_OK) ESP_LOGE(kTag, "reconnect failed: %s", esp_err_to_name(result));
        } else {
            ESP_LOGW(kTag, "association retries exhausted; continuing offline");
        }
    } else if (base == IP_EVENT && id == IP_EVENT_STA_GOT_IP) {
        s_retries = 0;
        s_connected.store(true, std::memory_order_release);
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
