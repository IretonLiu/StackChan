import 'dart:typed_data';

import 'local_asr.dart';
import 'local_tts.dart';
import 'openrouter.dart';

class TurnCancelled implements Exception {
  const TurnCancelled();
}

class CompletedTurn {
  const CompletedTurn({required this.decision, this.speechPcm});
  final PetDecision decision;

  /// This is prepared locally, not confirmation of device playback.
  final Uint8List? speechPcm;
}

/// Processes a complete, bounded, device-authorized turn. It does not segment
/// audio, send device commands, persist transcripts, or acquire the device's
/// microphone/speaker. The caller owns those responsibilities and must reject
/// stale results before any delivery.
class PetTurnProcessor {
  PetTurnProcessor({
    required this.asr,
    required this.llm,
    required this.tts,
    required this.readApiKey,
  });
  final LocalAsr asr;
  final OpenRouterDecisionClient llm;
  final LocalTts tts;
  final Future<String> Function() readApiKey;
  bool _busy = false, _closed = false;
  int _generation = 0;
  bool get busy => _busy;

  Future<CompletedTurn?> process(
    Uint8List completePcm, {
    required bool allowRest,
    required bool allowSpeech,
    required bool inConversation,
    List<ConversationMessage> history = const [],
  }) async {
    if (_busy || _closed) {
      throw StateError('Turn processor is unavailable or busy.');
    }
    final generation = _generation;
    _busy = true;
    void check() {
      if (_closed || generation != _generation) throw const TurnCancelled();
    }

    try {
      final transcript = await asr.transcribe(completePcm);
      check();
      if (transcript.trim().isEmpty) return null;
      final key = await readApiKey();
      check();
      final decision = await llm.decide(
        apiKey: key,
        finalTranscript: transcript,
        allowRest: allowRest,
        allowSpeech: allowSpeech,
        inConversation: inConversation,
        history: history,
      );
      check();
      if (decision.text == null) return CompletedTurn(decision: decision);
      final audio = await tts.synthesize(decision);
      check();
      return CompletedTurn(decision: decision, speechPcm: audio);
    } on AsrCancelled {
      throw const TurnCancelled();
    } on DecisionCancelled {
      throw const TurnCancelled();
    } on TtsCancelled {
      throw const TurnCancelled();
    } finally {
      _busy = false;
    }
  }

  void cancel() {
    _generation++;
    asr.cancel();
    llm.cancel();
    tts.cancel();
  }

  void close() {
    _closed = true;
    cancel();
    asr.close();
    llm.close();
    tts.close();
  }
}
