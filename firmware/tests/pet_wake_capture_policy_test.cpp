#include <pet/wake/pet_wake_capture_policy.h>

#include <array>
#include <cassert>
#include <cstdint>
#include <vector>

int main()
{
    using namespace pet::wake;
    WakeCaptureGate gate;
    // Below the old fixed threshold, but above the initial adaptive threshold.
    assert(gate.update(400));
    gate.reset();
    for (int i = 0; i < 100; ++i) assert(!gate.update(100));
    assert(gate.update(350));

    WakeReadFaultTracker failures;
    assert(!failures.failure() && failures.firstFailure());
    assert(!failures.failure());
    failures.reset();
    for (unsigned i = 1; i < WakeReadFaultTracker::kFailureLimit; ++i) assert(!failures.failure());
    assert(failures.failure());
    failures.reset();
    assert(!failures.failure());

    constexpr size_t samples_per_block = 2;
    std::array<int16_t, WakePreroll::kBlocks * samples_per_block> storage{};
    WakePreroll ring;
    assert(!ring.initialize(nullptr, samples_per_block));
    assert(ring.initialize(storage.data(), samples_per_block));
    for (int16_t i = 0; i < 25; ++i) {
        const int16_t block[] = {i, static_cast<int16_t>(-i)};
        assert(ring.push(block, samples_per_block));
    }
    const int16_t invalid[] = {1};
    assert(!ring.push(invalid, 1));
    std::vector<int16_t> first_samples;
    assert(ring.replay([&](const int16_t* data, size_t size) {
        assert(size == samples_per_block && data[1] == -data[0]);
        first_samples.push_back(data[0]);
        return true;
    }));
    assert(first_samples.size() == WakePreroll::kBlocks);
    for (size_t i = 0; i < first_samples.size(); ++i) assert(first_samples[i] == static_cast<int16_t>(i + 5));
    size_t callbacks = 0;
    assert(!ring.replay([&](const int16_t*, size_t) { return ++callbacks < 3; }));
    assert(callbacks == 3);
    ring.clear();
    callbacks = 0;
    assert(ring.replay([&](const int16_t*, size_t) { ++callbacks; return true; }));
    assert(callbacks == 0);
    return 0;
}
