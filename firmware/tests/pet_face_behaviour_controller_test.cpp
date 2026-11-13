#include <pet/behaviour/pet_face_behaviour_controller.h>

#include <cassert>

namespace {

using pet::behaviour::PetFaceAnimationCommand;
using pet::behaviour::PetFaceBehaviourController;
using pet::behaviour::PetFaceBehaviourState;
using pet::behaviour::PetFaceInput;

void testScreenTapAlertsButDoesNotBecomeHappy()
{
    PetFaceBehaviourController controller;
    static_cast<void>(controller.initialize(100));
    const auto output = controller.handle(PetFaceInput::ScreenTap, 200, 80);
    assert(output.animation == PetFaceAnimationCommand::ScreenTap);
    assert(controller.state() == PetFaceBehaviourState::Awake);
}

void testStrokeAndReleaseKeepHappyForThreeSeconds()
{
    PetFaceBehaviourController controller;
    const auto startup = controller.initialize(0);
    assert(startup.servo_power_changed && startup.servo_power && startup.servo_move);

    const auto petting = controller.handle(PetFaceInput::HeadStroke, 100, 80);
    assert(petting.animation == PetFaceAnimationCommand::HeadStroke);
    assert(petting.servo_move && petting.servo_pitch > 0);
    assert(controller.state() == PetFaceBehaviourState::Happy);

    static_cast<void>(controller.handle(PetFaceInput::HeadRelease, 200, 80));
    assert(controller.advance(3199, 80).animation == PetFaceAnimationCommand::None);
    const auto complete = controller.advance(3200, 80);
    assert(complete.animation == PetFaceAnimationCommand::HappyComplete);
    assert(complete.servo_move && complete.servo_yaw == 0 && complete.servo_pitch == 0);
    assert(controller.state() == PetFaceBehaviourState::Awake);
}

void testSleepAndWakeRestoreBrightness()
{
    PetFaceBehaviourController controller;
    static_cast<void>(controller.initialize(0));
    const auto sleepy = controller.advance(PetFaceBehaviourController::kSleepAfterMs, 81);
    assert(sleepy.animation == PetFaceAnimationCommand::SleepTimeout);
    assert(sleepy.brightness_changed && sleepy.brightness == 40);
    assert(sleepy.servo_move && sleepy.servo_pitch >= 0);
    assert(controller.state() == PetFaceBehaviourState::Sleepy);

    const auto release = controller.advance(PetFaceBehaviourController::kSleepAfterMs + 1200, 40);
    assert(release.servo_power_changed && !release.servo_power);

    const auto waking = controller.handle(PetFaceInput::ScreenTap, PetFaceBehaviourController::kSleepAfterMs + 1201, 40);
    assert(waking.animation == PetFaceAnimationCommand::Wake);
    assert(waking.brightness_changed && waking.brightness == 81);
    assert(waking.servo_power_changed && waking.servo_power && waking.servo_move);
    assert(controller.state() == PetFaceBehaviourState::Waking);
    assert(controller.advance(PetFaceBehaviourController::kSleepAfterMs + 2001, 81).animation ==
           PetFaceAnimationCommand::None);
    assert(controller.state() == PetFaceBehaviourState::Awake);
}

void testShutdownRestoresOnlyAnActiveSleepOverride()
{
    PetFaceBehaviourController controller;
    static_cast<void>(controller.initialize(0));
    assert(!controller.shutdown().brightness_changed);

    static_cast<void>(controller.advance(PetFaceBehaviourController::kSleepAfterMs, 81));
    const auto restore = controller.shutdown();
    assert(restore.brightness_changed && restore.brightness == 81);
    assert(!controller.shutdown().brightness_changed);
}

void testWakeWordAcknowledgesAndWakes()
{
    PetFaceBehaviourController controller;
    static_cast<void>(controller.initialize(0));
    assert(controller.handle(PetFaceInput::WakeWord, 1, 80).animation == PetFaceAnimationCommand::ScreenTap);
    static_cast<void>(controller.advance(PetFaceBehaviourController::kSleepAfterMs + 1, 80));
    const auto wake = controller.handle(PetFaceInput::WakeWord, PetFaceBehaviourController::kSleepAfterMs + 2, 40);
    assert(wake.animation == PetFaceAnimationCommand::Wake);
    assert(wake.brightness_changed && wake.brightness == 80);
    assert(wake.servo_power_changed && wake.servo_power);
}

void testShakeUsesAStartledHeadPose()
{
    PetFaceBehaviourController controller;
    static_cast<void>(controller.initialize(0));
    const auto startled = controller.handle(PetFaceInput::Shake, 100, 80);
    assert(startled.animation == PetFaceAnimationCommand::Shake);
    assert(startled.servo_move && startled.servo_pitch > 0 && startled.servo_yaw != 0);
    const auto returned = controller.advance(750, 80);
    assert(returned.servo_move && returned.servo_yaw == 0 && returned.servo_pitch == 0);
}

void testStrokeThatWakesThePetBecomesHappyAfterWake()
{
    PetFaceBehaviourController controller;
    static_cast<void>(controller.initialize(0));
    static_cast<void>(controller.advance(PetFaceBehaviourController::kSleepAfterMs, 70));
    const uint32_t wake_started = PetFaceBehaviourController::kSleepAfterMs + 1;
    assert(controller.handle(PetFaceInput::HeadStroke, wake_started, 35).animation == PetFaceAnimationCommand::Wake);
    assert(controller.state() == PetFaceBehaviourState::Waking);
    assert(controller.advance(wake_started + PetFaceBehaviourController::kWakeDurationMs - 1, 70).animation ==
           PetFaceAnimationCommand::None);
    assert(controller.advance(wake_started + PetFaceBehaviourController::kWakeDurationMs, 70).animation ==
           PetFaceAnimationCommand::HeadStroke);
    assert(controller.state() == PetFaceBehaviourState::Happy);
}

}  // namespace

int main()
{
    testScreenTapAlertsButDoesNotBecomeHappy();
    testStrokeAndReleaseKeepHappyForThreeSeconds();
    testSleepAndWakeRestoreBrightness();
    testShutdownRestoresOnlyAnActiveSleepOverride();
    testWakeWordAcknowledgesAndWakes();
    testShakeUsesAStartledHeadPose();
    testStrokeThatWakesThePetBecomesHappyAfterWake();
    return 0;
}
