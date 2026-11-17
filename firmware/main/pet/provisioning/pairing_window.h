/* SPDX-License-Identifier: MIT */
#pragma once

#include <cstdint>

namespace pet::provisioning {

/** Policy only: it does not generate passkeys or authenticate BLE peers.
 * The transport must derive link properties from the BLE stack, never from
 * data supplied by the peer. This policy does not authorize token delivery.
 */
class PairingWindow {
public:
    static constexpr uint32_t kWindowMs = 120000;
    static constexpr uint8_t kMaxFailures = 3;

    enum class State : uint8_t { Closed, Advertising, Authenticated, Locked };

    // Call only after the local user explicitly opens the pairing screen.
    void open(uint32_t now_ms);
    void close();
    void advance(uint32_t now_ms);

    // Call from the transport after checking the actual connection's BLE
    // security state; unauthenticated links count as failed attempts.
    bool acceptLink(uint32_t now_ms, bool encrypted, bool authenticated);
    void authenticationFailed(uint32_t now_ms);
    void disconnected(uint32_t now_ms);

    [[nodiscard]] State state() const { return state_; }
    [[nodiscard]] uint8_t failures() const { return failures_; }

private:
    State state_ = State::Closed;
    uint32_t deadline_ms_ = 0;
    uint8_t failures_ = 0;
};

}  // namespace pet::provisioning
