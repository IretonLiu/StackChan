import 'dart:typed_data';

import 'openrouter.dart';

/// A completed VAD turn provides a single-use asynchronous processing
/// function. Null means this frame did not complete a turn. Results are not
/// delivered until capture has stopped and device readiness is confirmed.
class TurnFrameResult {
  const TurnFrameResult.pending({this.speechDetected = false})
    : processing = null;
  const TurnFrameResult.completed(this.processing) : speechDetected = true;
  final Future<Uint8List?> Function()? processing;
  final bool speechDetected;
}

abstract interface class PetTurnEngine {
  bool get canListen;
  Future<void> startTurn();
  Future<TurnFrameResult> addFrame(Uint8List frame);
  Future<void> cancelTurn();
  Future<void> close();
}

/// Notify the wire session after a speech decision has been fully validated,
/// allowing microphone shutdown to overlap local synthesis.
abstract interface class PetSpeechHandoffSink {
  void setSpeechHandoff(void Function()? callback);
}

/// Receive only the capabilities negotiated from the current device session.
abstract interface class PetCapabilitySink {
  void setCapabilities(Set<String> capabilities);
}

/// Optional capability: engines that can surface a validated decision so a
/// reaction may be expressed even when the decision carries no speech.
abstract interface class PetReactionSink {
  void setReactionSink(void Function(PetDecision decision)? sink);
}

/// Receives delivery outcomes so conversation history reflects only replies
/// that the device actually played. Reset when the device session ends.
abstract interface class PetConversationLifecycle {
  void speechCompleted(bool completed);
  bool get endCaptureRequested;
  void resetConversation();
}

class UnavailableTurnEngine implements PetTurnEngine {
  const UnavailableTurnEngine();
  @override
  bool get canListen => false;
  @override
  Future<void> startTurn() async =>
      throw StateError('No audio engine configured.');
  @override
  Future<TurnFrameResult> addFrame(Uint8List frame) async =>
      throw StateError('No audio engine configured.');
  @override
  Future<void> cancelTurn() async {}
  @override
  Future<void> close() async {}
}
