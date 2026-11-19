#include <hal/pet/pet_wifi_retry_policy.h>

#include <cassert>
#include <cstdint>

int main()
{
    using pet::hardware::wifiRetryDelayMs;
    assert(wifiRetryDelayMs(0) == 1000);
    assert(wifiRetryDelayMs(1) == 2000);
    assert(wifiRetryDelayMs(4) == 16000);
    assert(wifiRetryDelayMs(5) == 30000);
    assert(wifiRetryDelayMs(6) == 30000);
    assert(wifiRetryDelayMs(UINT32_MAX) == 30000);
    return 0;
}
