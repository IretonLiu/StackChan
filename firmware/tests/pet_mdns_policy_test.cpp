#include <hal/pet/pet_mdns_policy.h>
#include <cassert>
#include <cstdint>
#include <initializer_list>
using pet::hardware::validDiscoveryCandidate;
using pet::hardware::validDiscoveryTlsName;
constexpr uint32_t ip(unsigned a, unsigned b, unsigned c, unsigned d) { return (a << 24) | (b << 16) | (c << 8) | d; }
int main()
{
    constexpr auto local = ip(192,168,1,8), mask = ip(255,255,255,0);
    assert(validDiscoveryCandidate(ip(192,168,1,7), local, mask, 8443, 8443));
    assert(!validDiscoveryCandidate(ip(192,168,1,7), local, mask, 443, 8443));
    assert(!validDiscoveryCandidate(ip(192,168,2,7), local, mask, 8443, 8443));
    assert(!validDiscoveryCandidate(local, local, mask, 8443, 8443));
    assert(!validDiscoveryCandidate(ip(192,168,1,0), local, mask, 8443, 8443));
    assert(!validDiscoveryCandidate(ip(192,168,1,255), local, mask, 8443, 8443));
    assert(!validDiscoveryCandidate(ip(8,8,8,8), local, 0, 8443, 8443));
    assert(!validDiscoveryCandidate(ip(192,168,1,7), local, ip(255,0,255,0), 8443, 8443));
    pet::hardware::DiscoveryCandidates candidates;
    assert(candidates.size() == 0 && candidates.select(0) == 0);
    candidates.add(1); candidates.add(1); candidates.add(2); candidates.add(3); candidates.add(4); candidates.add(5);
    assert(candidates.size() == 4);
    assert(candidates.select(0) == 1 && candidates.select(1) == 2 && candidates.select(4) == 1);
    assert(validDiscoveryTlsName("phone-123.kiwi.local"));
    for (auto s : {"", "192.168.0.5", "Phone.local", "*.local", ".local", "phone.local.", "phone-.local", "phone", "phone\n.local"})
        assert(!validDiscoveryTlsName(s));
}
