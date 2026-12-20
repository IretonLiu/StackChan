#include "pet_mdns_discovery.h"
#include "pet_mdns_policy.h"
#include <sdkconfig.h>

#if CONFIG_PET_POC_MDNS_DISCOVERY
#include <esp_log.h>
#include <esp_netif.h>
#include <mdns.h>
#include <cstdio>

namespace pet::hardware {
namespace {
constexpr const char* kTag = "PetMdns";
constexpr size_t kMaxCandidates = DiscoveryCandidates::kMax;
constexpr uint32_t kQueryTimeoutMs = 2000;
uint32_t s_next_candidate = 0;  // Only the single handshake task calls this.
bool s_mdns_ready = false;
}

bool discoverPhoneEndpoint(char* address, size_t size, uint16_t expected_port)
{
    if (address == nullptr || size < 16 || expected_port == 0) return false;
    address[0] = '\0';
    auto* station = esp_netif_get_handle_from_ifkey("WIFI_STA_DEF");
    esp_netif_ip_info_t info{};
    if (station == nullptr || esp_netif_get_ip_info(station, &info) != ESP_OK || info.ip.addr == 0) return false;
    if (!s_mdns_ready) {
        const auto err = mdns_init();
        if (err != ESP_OK) {
            ESP_LOGW(kTag, "mDNS initialization failed (%d)", static_cast<int>(err));
            return false;
        }
        s_mdns_ready = true;
    }
    mdns_result_t* results = nullptr;
    const auto status = mdns_query_ptr("_kiwi-pet", "_tcp", kQueryTimeoutMs, kMaxCandidates, &results);
    DiscoveryCandidates candidates;
    unsigned result_count = 0, station_count = 0, v4_count = 0;
    if (status == ESP_OK) {
        for (auto* result = results; result != nullptr && candidates.size() < kMaxCandidates; result = result->next) {
            ++result_count;
            if (result->esp_netif != station) continue;
            ++station_count;
            for (auto* item = result->addr; item != nullptr && candidates.size() < kMaxCandidates; item = item->next) {
                if (item->addr.type != ESP_IPADDR_TYPE_V4) continue;
                ++v4_count;
                const uint32_t ip = esp_netif_htonl(item->addr.u_addr.ip4.addr);
                if (!validDiscoveryCandidate(ip, esp_netif_htonl(info.ip.addr), esp_netif_htonl(info.netmask.addr),
                                             result->port, expected_port)) continue;
                candidates.add(ip);
            }
        }
    }
    if (results != nullptr) mdns_query_results_free(results);
    if (candidates.size() == 0) {
        ESP_LOGI(kTag, "No eligible phone service (query=%d results=%u station=%u ipv4=%u)",
                 static_cast<int>(status), result_count, station_count, v4_count);
        return false;
    }
    const uint32_t chosen = candidates.select(s_next_candidate++);
    const int n = std::snprintf(address, size, "%u.%u.%u.%u", static_cast<unsigned>(chosen >> 24),
                                static_cast<unsigned>((chosen >> 16) & 255),
                                static_cast<unsigned>((chosen >> 8) & 255), static_cast<unsigned>(chosen & 255));
    return n > 0 && static_cast<size_t>(n) < size;
}
}  // namespace pet::hardware
#else
namespace pet::hardware {
bool discoverPhoneEndpoint(char*, size_t, uint16_t) { return false; }
}
#endif
