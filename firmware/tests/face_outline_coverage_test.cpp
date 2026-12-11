/* SPDX-License-Identifier: MIT */
#include <pet/face/face_outline_coverage.h>

#include <array>
#include <cassert>
#include <random>

int main()
{
    using namespace pet::face;
    std::array<uint8_t, 5> row{};
    std::array<int16_t, 6> delta{};
    const auto resolveRow = [&] {
        int16_t interior = 0;
        for (size_t x = 0; x < row.size(); ++x) {
            interior += delta[x];
            row[x] = static_cast<uint8_t>(interior + row[x]);
        }
    };
    // Four subrows with progressively longer spans.
    accumulateOutlineSpan(row.data(), delta.data(), 0, 4, 16, 24);
    accumulateOutlineSpan(row.data(), delta.data(), 0, 4, 16, 32);
    accumulateOutlineSpan(row.data(), delta.data(), 0, 4, 16, 40);
    accumulateOutlineSpan(row.data(), delta.data(), 0, 4, 16, 48);
    resolveRow();
    assert(resolveOutlineCoverage(row[0]) == 0);
    assert(resolveOutlineCoverage(row[1]) == 14);
    assert(resolveOutlineCoverage(row[2]) == 6);
    assert(resolveOutlineCoverage(row[3]) == 0);

    row.fill(0);
    delta.fill(0);
    for (int i = 0; i < 4; ++i) accumulateOutlineSpan(row.data(), delta.data(), 2, 2, 16, 64);
    resolveRow();
    assert(row[1] == 0 && resolveOutlineCoverage(row[2]) == 16 && row[3] == 0);
    row.fill(0);
    delta.fill(0);
    for (int i = 0; i < 4; ++i) accumulateOutlineSpan(row.data(), delta.data(), 0, 4, 8, 72);
    resolveRow();
    assert(resolveOutlineCoverage(row[0]) == 8 && resolveOutlineCoverage(row[1]) == 16 &&
           resolveOutlineCoverage(row[3]) == 16 && resolveOutlineCoverage(row[4]) == 8);
    row.fill(0);
    delta.fill(0);
    // Separate spans within one subrow can share the same pixel.
    accumulateOutlineSpan(row.data(), delta.data(), 0, 4, 16, 20);
    accumulateOutlineSpan(row.data(), delta.data(), 0, 4, 24, 28);
    resolveRow();
    assert(row[1] == 8 && resolveOutlineCoverage(row[1]) == 2);

    // Compare the difference-array optimization against direct Q4 coverage
    // for varied subpixel spans and clipping windows.
    std::mt19937 rng(42);
    for (int trial = 0; trial < 10000; ++trial) {
        row.fill(0);
        delta.fill(0);
        std::array<uint8_t, 5> expected{};
        const int left = rng() % 5;
        const int right = left + rng() % (5 - left);
        for (int sub = 0; sub < 4; ++sub) {
            const int begin = rng() % 81;
            const int end = begin + rng() % (81 - begin);
            accumulateOutlineSpan(row.data(), delta.data(), left, right, begin, end);
            for (int x = left; x <= right; ++x)
                expected[x] += scanlineCoverageQ4(begin, end, x);
        }
        resolveRow();
        assert(row == expected);
    }
    return 0;
}
