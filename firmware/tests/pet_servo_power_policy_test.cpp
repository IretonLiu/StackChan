/* SPDX-License-Identifier: MIT */
#include <hal/pet/pet_servo_power_policy.h>
#include <cassert>
#include <string>

struct FakePort final : PetServoPowerPort {
    std::string calls;
    bool disable_ok=true, stage_ok=true, enable_ok=true;
    void setRail(bool enabled) override { calls += enabled ? "rail-on;" : "rail-off;"; }
    void waitForServoBoot() override { calls += "wait;"; }
    bool setBothTorque(bool enabled) override
    {
        calls += enabled ? "torque-on;" : "torque-off;";
        return enabled ? enable_ok : disable_ok;
    }
    bool stageBothCurrentPositions() override { calls += "stage-current;"; return stage_ok; }
};

int main()
{
    FakePort ok;
    assert(PetServoPowerPolicy::arm(ok));
    assert(ok.calls=="rail-on;wait;torque-off;stage-current;torque-on;");

    FakePort cannot_disable; cannot_disable.disable_ok=false;
    assert(!PetServoPowerPolicy::arm(cannot_disable));
    assert(cannot_disable.calls=="rail-on;wait;torque-off;torque-off;rail-off;");

    FakePort invalid_feedback; invalid_feedback.stage_ok=false;
    assert(!PetServoPowerPolicy::arm(invalid_feedback));
    assert(invalid_feedback.calls=="rail-on;wait;torque-off;stage-current;torque-off;rail-off;");

    FakePort cannot_enable; cannot_enable.enable_ok=false;
    assert(!PetServoPowerPolicy::arm(cannot_enable));
    assert(cannot_enable.calls=="rail-on;wait;torque-off;stage-current;torque-on;torque-off;rail-off;");
}
