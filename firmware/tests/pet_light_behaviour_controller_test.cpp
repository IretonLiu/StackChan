#include <pet/behaviour/pet_light_behaviour_controller.h>

#include <cassert>

namespace {

using pet::behaviour::PetFaceAnimationCommand;
using pet::behaviour::PetLightBehaviourController;

uint32_t channel(uint32_t rgb, unsigned shift)
{
    return (rgb >> shift) & 0xffu;
}

void testServoPowerDrivesArmedAndReleasedColours()
{
    PetLightBehaviourController lights;
    lights.initialize(0);

    const auto released = lights.advance(0, false, false, 0);
    assert(released.changed);
    const auto armed = lights.advance(200, true, false, 0);
    assert(armed.changed);
    // The armed colour is cyan-dominant, the released colour blue-dominant.
    assert(channel(armed.left_rgb, 8) > channel(released.left_rgb, 8));
    assert(armed.left_rgb == armed.right_rgb);
}

void testYawMotionBrightensTheMatchingSide()
{
    PetLightBehaviourController lights;
    lights.initialize(0);
    static_cast<void>(lights.advance(0, true, true, 0));

    const auto rightward = lights.advance(120, true, true, 120);
    assert(rightward.changed);
    assert(channel(rightward.left_rgb, 8) > channel(rightward.right_rgb, 8));

    const auto leftward = lights.advance(240, true, true, -120);
    assert(leftward.changed);
    assert(channel(leftward.right_rgb, 8) > channel(leftward.left_rgb, 8));

    // Pitch-only movement keeps both rings equal.
    const auto centred = lights.advance(360, true, true, -120);
    assert(centred.changed);
    assert(centred.left_rgb == centred.right_rgb);
}

void testHappyAndStartledOverridesWinOverMotion()
{
    PetLightBehaviourController lights;
    lights.initialize(0);
    static_cast<void>(lights.advance(0, true, true, 0));

    lights.notifyBehaviourCommand(PetFaceAnimationCommand::HeadStroke, 100);
    const auto happy = lights.advance(200, true, true, 200);
    assert(happy.changed);
    // Happy is pink: red dominates green.
    assert(channel(happy.left_rgb, 16) > channel(happy.left_rgb, 8));
    assert(happy.left_rgb == happy.right_rgb);

    lights.notifyBehaviourCommand(PetFaceAnimationCommand::Shake, 300);
    const auto startled = lights.advance(400, true, true, -200);
    assert(startled.changed);
    assert(channel(startled.left_rgb, 16) > channel(startled.left_rgb, 0));

    // Startled expires and mechanical feedback resumes.
    const auto recovered = lights.advance(1200, true, false, 0);
    assert(recovered.changed);
    assert(channel(recovered.left_rgb, 8) > channel(recovered.left_rgb, 16));
}

void testSleepPulseSurvivesServoReleaseAndWakeClearsIt()
{
    PetLightBehaviourController lights;
    lights.initialize(0);
    lights.notifyBehaviourCommand(PetFaceAnimationCommand::SleepTimeout, 100);

    const auto asleep = lights.advance(200, false, false, 0);
    assert(asleep.changed && asleep.left_rgb == 0 && asleep.right_rgb == 0);
    assert(!lights.advance(400, false, false, 0).changed);
    // Recording indication always wins if microphone ownership occurs while
    // sleeping, and darkness is restored when it ends.
    const auto recording = lights.advance(401, false, false, 0, true);
    assert(recording.changed && recording.left_rgb == 0xC00000 && recording.right_rgb == 0xC00000);
    const auto dark_again = lights.advance(402, false, false, 0, false);
    assert(dark_again.changed && dark_again.left_rgb == 0 && dark_again.right_rgb == 0);

    lights.notifyBehaviourCommand(PetFaceAnimationCommand::Wake, 1000);
    const auto waking = lights.advance(1100, true, false, 0);
    assert(waking.changed);
    assert(channel(waking.left_rgb, 8) > channel(waking.left_rgb, 16));
}

void testDecorativeLightsAreDimmedButRecordingRemainsVisible()
{
    PetLightBehaviourController lights;
    lights.initialize(0);
    const auto armed = lights.advance(0, true, false, 0);
    assert(armed.changed && armed.left_rgb == 0x001D1E);  // 15% cyan
    const auto moving = lights.advance(100, true, true, 100);
    assert(moving.changed);
    assert(channel(moving.left_rgb, 8) <= 38 && channel(moving.left_rgb, 0) <= 38);
    lights.notifyBehaviourCommand(PetFaceAnimationCommand::HeadStroke, 200);
    const auto happy = lights.advance(200, true, false, 0);
    assert(happy.changed && channel(happy.left_rgb, 16) <= 38);
    const auto recording = lights.advance(201, true, false, 0, true);
    assert(recording.changed && recording.left_rgb == 0xC00000 && recording.right_rgb == 0xC00000);
}

void testSessionIndicatorOverridesAndRestoresLights()
{
    PetLightBehaviourController lights;
    lights.initialize(0);
    lights.notifyBehaviourCommand(PetFaceAnimationCommand::HeadStroke, 0);
    const auto happy = lights.advance(0, true, false, 0);
    assert(happy.changed);
    const auto recording = lights.advance(1, true, false, 0, true);
    assert(recording.changed && recording.left_rgb == 0xC00000 && recording.right_rgb == 0xC00000);
    lights.notifyBehaviourCommand(PetFaceAnimationCommand::Shake, 2);
    assert(!lights.advance(2, true, true, 100, true).changed);
    const auto restored = lights.advance(3, true, false, 0, false);
    assert(restored.changed && restored.left_rgb != 0xC00000);
}

void testUnchangedFramesAreNotRepublished()
{
    PetLightBehaviourController lights;
    lights.initialize(0);
    static_cast<void>(lights.advance(0, true, false, 0));
    assert(!lights.advance(160, true, false, 0).changed);
}

}  // namespace

int main()
{
    testServoPowerDrivesArmedAndReleasedColours();
    testYawMotionBrightensTheMatchingSide();
    testHappyAndStartledOverridesWinOverMotion();
    testSleepPulseSurvivesServoReleaseAndWakeClearsIt();
    testDecorativeLightsAreDimmedButRecordingRemainsVisible();
    testSessionIndicatorOverridesAndRestoresLights();
    testUnchangedFramesAreNotRepublished();
    return 0;
}
