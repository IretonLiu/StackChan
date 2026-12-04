/* SPDX-License-Identifier: MIT */
#pragma once

/** Pet-only, fail-closed servo-rail arming sequence. The device-specific port
 * performs real UART reads and verified writes; a failed step removes power.
 * The rail can power up before the servo accepts commands, so software cannot
 * guarantee zero movement during the physical rail/servo boot interval. */
class PetServoPowerPort {
public:
    virtual ~PetServoPowerPort() = default;
    virtual void setRail(bool enabled) = 0;
    virtual void waitForServoBoot() = 0;
    virtual bool setBothTorque(bool enabled) = 0;
    virtual bool stageBothCurrentPositions() = 0;
};

class PetServoPowerPolicy {
public:
    static bool arm(PetServoPowerPort& port)
    {
        port.setRail(true);
        port.waitForServoBoot();
        if (port.setBothTorque(false) && port.stageBothCurrentPositions() && port.setBothTorque(true)) return true;
        // Best-effort torque release, then remove the rail even if the bus is
        // unresponsive. Never move on guessed or invalid position feedback.
        (void)port.setBothTorque(false);
        port.setRail(false);
        return false;
    }
};
