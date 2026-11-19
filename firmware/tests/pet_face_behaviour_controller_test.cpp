#include <pet/behaviour/pet_face_behaviour_controller.h>
#include <pet/behaviour/pet_command_bridge.h>

#include <cassert>
#include <cstring>
#include <initializer_list>

namespace {

using pet::behaviour::PetFaceAnimationCommand;
using pet::behaviour::PetFaceBehaviourController;
using pet::behaviour::PetFaceBehaviourState;
using pet::behaviour::PetFaceInput;

void testCommandBridgeResultsAndSessionIsolation()
{
    using namespace pet::behaviour;
    PetCommandBridge bridge;
    PetCommand incoming;
    std::strcpy(incoming.id, "abc123");
    incoming.request = {PetExpression::Happy, 2000};
    incoming.ttl_ms = 3000;
    assert(bridge.submit(incoming) == PetExpressionSubmitResult::Busy);
    assert(bridge.startSession());
    assert(bridge.submit(incoming) == PetExpressionSubmitResult::Queued);
    assert(bridge.submit(incoming) == PetExpressionSubmitResult::Busy);
    PetCommand accepted;
    assert(bridge.take(accepted) && bridge.isCurrent(accepted));
    assert(bridge.finish(accepted, PetCommandStatus::Started) == PetCommandBridge::Finish::Stored);
    PetCommandResult result;
    assert(bridge.takeResult(result));
    assert(std::strcmp(result.id, "abc123") == 0 && result.status == PetCommandStatus::Started);
    assert(!bridge.takeResult(result));
    assert(bridge.submit(incoming) == PetExpressionSubmitResult::Queued);
    assert(bridge.take(accepted));
    assert(bridge.endSession());
    assert(!bridge.isCurrent(accepted));
    assert(bridge.startSession());
    assert(bridge.finish(accepted, PetCommandStatus::Started) == PetCommandBridge::Finish::Obsolete);
    assert(!bridge.takeResult(result));
    incoming.ttl_ms = 5001;
    assert(bridge.submit(incoming) == PetExpressionSubmitResult::Invalid);
    incoming.ttl_ms = 3000;
    incoming.kind = PetCommandKind::Rest;
    incoming.request = {};  // Rest is a discrete action, not an expression.
    assert(bridge.submit(incoming) == PetExpressionSubmitResult::Queued);
    assert(bridge.take(accepted) && accepted.kind == PetCommandKind::Rest);
    assert(bridge.finish(accepted, PetCommandStatus::Started) == PetCommandBridge::Finish::Stored);
    assert(bridge.takeResult(result) && result.status == PetCommandStatus::Started);
}

void testExpressionMailboxIsBoundedAndRejectsInvalidRequests()
{
    using namespace pet::behaviour;
    PetExpressionMailbox mailbox;
    PetExpressionRequest out;
    assert(!mailbox.take(out));
    assert(mailbox.submit({PetExpression::Happy, 499}) == PetExpressionSubmitResult::Invalid);
    assert(mailbox.submit({static_cast<PetExpression>(255), 1000}) == PetExpressionSubmitResult::Invalid);
    assert(mailbox.submit({PetExpression::Happy, 2000}) == PetExpressionSubmitResult::Queued);
    assert(mailbox.submit({PetExpression::Alert, 2000}) == PetExpressionSubmitResult::Busy);
    assert(mailbox.take(out) && out.expression == PetExpression::Happy && out.duration_ms == 2000);
    assert(!mailbox.take(out));
    assert(mailbox.submit({PetExpression::Alert, 5000}) == PetExpressionSubmitResult::Queued);
}

void testServerExpressionsExpireAndNeverFakePetting()
{
    using namespace pet::behaviour;
    const PetExpression expressions[] = {PetExpression::Idle, PetExpression::Alert, PetExpression::Startled,
                                         PetExpression::Happy, PetExpression::Sleepy, PetExpression::Waking};
    const char* goals[] = {"idle", "alert", "startled", "happy", "sleepy", "waking"};
    for (size_t i = 0; i < sizeof(expressions) / sizeof(expressions[0]); ++i) {
        const auto expression = expressions[i];
        PetFaceBehaviourController controller;
        static_cast<void>(controller.initialize(0));
        assert(expressionGoalId(expression) != nullptr);
        assert(std::strcmp(expressionGoalId(expression), goals[i]) == 0);
        assert(controller.beginServerExpression({expression, 500}, 100) == PetExpressionPolicyResult::Allowed);
        assert(controller.state() == PetFaceBehaviourState::Awake);
        assert(controller.beginServerExpression({expression, 500}, 101) == PetExpressionPolicyResult::Busy);
        assert(!controller.advance(599, 80).reset_expression);
        const auto expired = controller.advance(600, 80);
        assert(expired.reset_expression && expired.animation == PetFaceAnimationCommand::None);
        assert(!expired.servo_move && controller.state() == PetFaceBehaviourState::Awake);
        assert(!controller.serverExpressionActive());
    }
    PetFaceBehaviourController controller;
    static_cast<void>(controller.initialize(0));
    assert(controller.beginServerExpression({PetExpression::Happy, 5001}, 0) == PetExpressionPolicyResult::Invalid);
}

void testProcessingCueIsReplaceableAndLocallyInterruptible()
{
    using namespace pet::behaviour;
    PetFaceBehaviourController controller;
    static_cast<void>(controller.initialize(0));
    assert(controller.beginProcessingCue(100) == PetExpressionPolicyResult::Allowed);
    assert(controller.processingCueActive());
    assert(controller.beginProcessingCue(101) == PetExpressionPolicyResult::Busy);
    assert(controller.beginServerExpression({PetExpression::Happy, 2000}, 200, true) == PetExpressionPolicyResult::Allowed);
    assert(!controller.processingCueActive() && controller.serverExpressionActive());
    assert(!controller.advance(600, 80, true).reset_expression);  // old cue expiry cannot cancel real intent
    assert(controller.advance(2200, 80, true).reset_expression);
    assert(controller.beginProcessingCue(2300) == PetExpressionPolicyResult::Allowed);
    const auto tap = controller.handle(PetFaceInput::ScreenTap, 2400, 80);
    assert(tap.animation == PetFaceAnimationCommand::ScreenTap && !controller.processingCueActive());
}

void testLocalInteractionAndSleepOverrideServerExpressions()
{
    using namespace pet::behaviour;
    PetFaceBehaviourController controller;
    static_cast<void>(controller.initialize(0));
    assert(controller.beginServerExpression({PetExpression::Happy, 2000}, 100) == PetExpressionPolicyResult::Allowed);
    const auto press = controller.handle(PetFaceInput::HeadPress, 200, 80);
    assert(press.reset_expression && press.animation == PetFaceAnimationCommand::None);
    assert(!controller.serverExpressionActive());
    assert(controller.beginServerExpression({PetExpression::Alert, 2000}, 300) == PetExpressionPolicyResult::Allowed);
    const auto tap = controller.handle(PetFaceInput::ScreenTap, 400, 80);
    assert(!tap.reset_expression && tap.animation == PetFaceAnimationCommand::ScreenTap);
    assert(!controller.serverExpressionActive());

    static_cast<void>(controller.initialize(0));
    assert(controller.beginServerExpression({PetExpression::Happy, 5000}, 119999) == PetExpressionPolicyResult::Allowed);
    const auto sleep = controller.advance(PetFaceBehaviourController::kSleepAfterMs, 80);
    assert(sleep.animation == PetFaceAnimationCommand::SleepTimeout && !sleep.reset_expression);
    assert(!controller.serverExpressionActive());
    assert(controller.beginServerExpression({PetExpression::Waking, 1000}, 120001) == PetExpressionPolicyResult::Busy);
}

void testServerExpressionDeadlineWrapsSafely()
{
    using namespace pet::behaviour;
    PetFaceBehaviourController controller;
    constexpr uint32_t start = 0xffffff00u;
    static_cast<void>(controller.initialize(start));
    assert(controller.beginServerExpression({PetExpression::Happy, 500}, start) == PetExpressionPolicyResult::Allowed);
    assert(!controller.advance(start + 499u, 80).reset_expression);
    assert(controller.advance(start + 500u, 80).reset_expression);
}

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

void testAudioSessionInhibitsSleepAndRestartsIdleTimer()
{
    PetFaceBehaviourController controller;
    static_cast<void>(controller.initialize(0));
    // An arbitrarily long session must not reach the normal idle timeout.
    for (uint32_t now : {119999u, 120000u, 240000u, 600000u}) {
        const auto output = controller.advance(now, 80, true);
        assert(output.animation != PetFaceAnimationCommand::SleepTimeout);
        assert(!output.brightness_changed);
        assert(controller.state() == PetFaceBehaviourState::Awake);
    }
    // Once audio ends, grant a full idle interval, not the remainder of an old one.
    static_cast<void>(controller.advance(600001, 80, false));
    assert(controller.advance(720000, 80, false).animation != PetFaceAnimationCommand::SleepTimeout);
    assert(controller.advance(720001, 80, false).animation == PetFaceAnimationCommand::SleepTimeout);
}

void testSleepyExpressionCannotRunDuringAudio()
{
    using namespace pet::behaviour;
    PetFaceBehaviourController controller;
    static_cast<void>(controller.initialize(0));
    assert(controller.beginServerExpression({PetExpression::Sleepy, 2000}, 10, true) == PetExpressionPolicyResult::Busy);
    assert(controller.beginServerExpression({PetExpression::Happy, 2000}, 20, true) == PetExpressionPolicyResult::Allowed);
    assert(!controller.advance(100, 80, true).reset_expression);
    static_cast<void>(controller.handle(PetFaceInput::HeadPress, 200, 80));
    // If a sleepy pose began before the session, entering it clears the pose.
    assert(controller.beginServerExpression({PetExpression::Sleepy, 2000}, 300, false) == PetExpressionPolicyResult::Allowed);
    const auto output = controller.advance(301, 80, true);
    assert(output.reset_expression && !controller.serverExpressionActive());
}

void testExplicitRestUsesLocalSleepAndRespectsAudioAndTouch()
{
    using namespace pet::behaviour;
    PetFaceBehaviourController controller;
    PetFaceBehaviourOutput output;
    static_cast<void>(controller.initialize(0));
    assert(controller.requestRest(10, 80, true, output) == PetExpressionPolicyResult::Busy);
    assert(controller.state() == PetFaceBehaviourState::Awake);
    assert(controller.requestRest(20, 80, false, output) == PetExpressionPolicyResult::Allowed);
    assert(output.animation == PetFaceAnimationCommand::SleepTimeout);
    assert(output.brightness_changed && output.brightness == 40);
    assert(controller.state() == PetFaceBehaviourState::Sleepy);
    assert(controller.requestRest(21, 40, false, output) == PetExpressionPolicyResult::Allowed);
    assert(!output.brightness_changed);  // already resting; no double dimming
    const auto release = controller.advance(1220, 40);
    assert(release.servo_power_changed && !release.servo_power);
    const auto wake = controller.handle(PetFaceInput::WakeWord, 1300, 40);
    assert(wake.animation == PetFaceAnimationCommand::Wake && wake.brightness == 80);
    assert(controller.requestRest(1301, 80, false, output) == PetExpressionPolicyResult::Busy);
}

void testSessionStartedWhileAsleepWakesLocally()
{
    PetFaceBehaviourController controller;
    static_cast<void>(controller.initialize(0));
    static_cast<void>(controller.advance(PetFaceBehaviourController::kSleepAfterMs, 80));
    const auto wake = controller.advance(PetFaceBehaviourController::kSleepAfterMs + 1, 40, true);
    assert(wake.animation == PetFaceAnimationCommand::Wake);
    assert(wake.brightness_changed && wake.brightness == 80);
    assert(controller.state() == PetFaceBehaviourState::Waking);
}

void testAudioSessionTimerWrapsSafely()
{
    PetFaceBehaviourController controller;
    constexpr uint32_t start = 0xffffff00u;
    static_cast<void>(controller.initialize(start));
    static_cast<void>(controller.advance(start + 100u, 80, true));
    const uint32_t ended = start + 500u;
    static_cast<void>(controller.advance(ended, 80, false));
    assert(controller.advance(ended + PetFaceBehaviourController::kSleepAfterMs - 1u, 80, false).animation !=
           PetFaceAnimationCommand::SleepTimeout);
    assert(controller.advance(ended + PetFaceBehaviourController::kSleepAfterMs, 80, false).animation ==
           PetFaceAnimationCommand::SleepTimeout);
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
    testCommandBridgeResultsAndSessionIsolation();
    testExpressionMailboxIsBoundedAndRejectsInvalidRequests();
    testServerExpressionsExpireAndNeverFakePetting();
    testProcessingCueIsReplaceableAndLocallyInterruptible();
    testLocalInteractionAndSleepOverrideServerExpressions();
    testServerExpressionDeadlineWrapsSafely();
    testScreenTapAlertsButDoesNotBecomeHappy();
    testStrokeAndReleaseKeepHappyForThreeSeconds();
    testAudioSessionInhibitsSleepAndRestartsIdleTimer();
    testSleepyExpressionCannotRunDuringAudio();
    testExplicitRestUsesLocalSleepAndRespectsAudioAndTouch();
    testSessionStartedWhileAsleepWakesLocally();
    testAudioSessionTimerWrapsSafely();
    testSleepAndWakeRestoreBrightness();
    testShutdownRestoresOnlyAnActiveSleepOverride();
    testWakeWordAcknowledgesAndWakes();
    testShakeUsesAStartledHeadPose();
    testStrokeThatWakesThePetBecomesHappyAfterWake();
    return 0;
}
