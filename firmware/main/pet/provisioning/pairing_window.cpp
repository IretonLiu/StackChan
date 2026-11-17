/* SPDX-License-Identifier: MIT */
#include "pairing_window.h"

namespace pet::provisioning {

void PairingWindow::open(uint32_t now_ms)
{
    state_ = State::Advertising;
    deadline_ms_ = now_ms + kWindowMs;
    failures_ = 0;
}

void PairingWindow::close()
{
    state_ = State::Closed;
    deadline_ms_ = 0;
    failures_ = 0;
}

void PairingWindow::advance(uint32_t now_ms)
{
    if ((state_ == State::Advertising || state_ == State::Authenticated) &&
        static_cast<int32_t>(now_ms - deadline_ms_) >= 0) {
        close();
    }
}

bool PairingWindow::acceptLink(uint32_t now_ms, bool encrypted, bool authenticated)
{
    advance(now_ms);
    if (state_ != State::Advertising) return false;
    if (!encrypted || !authenticated) {
        authenticationFailed(now_ms);
        return false;
    }
    state_ = State::Authenticated;
    return true;
}

void PairingWindow::authenticationFailed(uint32_t now_ms)
{
    advance(now_ms);
    if (state_ != State::Advertising) return;
    if (++failures_ >= kMaxFailures) state_ = State::Locked;
}

void PairingWindow::disconnected(uint32_t now_ms)
{
    advance(now_ms);
    if (state_ == State::Authenticated) state_ = State::Advertising;
}

}  // namespace pet::provisioning
