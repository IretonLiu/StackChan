#include <pet/provisioning/pairing_window.h>

#include <cassert>
#include <cstdint>
#include <limits>

using pet::provisioning::PairingWindow;

int main()
{
    PairingWindow pairing;
    assert(pairing.state() == PairingWindow::State::Closed);
    assert(!pairing.acceptLink(1, true, true));

    pairing.open(100);
    assert(!pairing.acceptLink(101, false, true));
    assert(!pairing.acceptLink(102, true, false));
    assert(pairing.failures() == 2);
    assert(pairing.acceptLink(103, true, true));
    assert(pairing.state() == PairingWindow::State::Authenticated);
    pairing.disconnected(104);
    assert(pairing.state() == PairingWindow::State::Advertising);
    pairing.authenticationFailed(105);
    assert(pairing.state() == PairingWindow::State::Locked);
    assert(!pairing.acceptLink(106, true, true));

    // A new local UI action explicitly opens a new window.
    pairing.open(200);
    pairing.advance(200 + PairingWindow::kWindowMs - 1);
    assert(pairing.state() == PairingWindow::State::Advertising);
    assert(!pairing.acceptLink(200 + PairingWindow::kWindowMs, true, true));
    assert(pairing.state() == PairingWindow::State::Closed);

    const uint32_t start = std::numeric_limits<uint32_t>::max() - 1000;
    pairing.open(start);
    pairing.advance(start + PairingWindow::kWindowMs - 1);
    assert(pairing.state() == PairingWindow::State::Advertising);
    pairing.advance(start + PairingWindow::kWindowMs);
    assert(pairing.state() == PairingWindow::State::Closed);

    pairing.open(0);
    assert(pairing.acceptLink(1, true, true));
    pairing.advance(PairingWindow::kWindowMs);
    assert(pairing.state() == PairingWindow::State::Closed);
    return 0;
}
