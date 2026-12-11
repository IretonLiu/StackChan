// Public constructor parameter names intentionally differ from private fields.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';

import 'package:flutter/foundation.dart';

import 'local_asr.dart';
import 'local_tts.dart';
import 'local_vad.dart';
import 'openrouter.dart';
import 'turn_engine.dart';

/// Real on-phone pipeline: one VAD session, then ASR, one validated OpenRouter
/// decision and phone TTS. No partial transcript or model output reaches the
/// device, and a cancelled or superseded turn never produces speech.
/// Wake detection happens on the device; it can consume the start of the
/// command. Accept only short, explicit chat commands, including clipped
/// starts. This may treat a standalone "chat" after wake as the trigger.
bool isChatTrigger(String transcript) {
  final normalized = transcript
      .toLowerCase()
      .replaceAll(RegExp(r"[’']"), '')
      .replaceAll(RegExp(r'[^a-z0-9]+'), ' ')
      .trim()
      .replaceAll(RegExp(r'\s+'), ' ');
  return RegExp(
    r'^(?:hi stack chan )?(?:(?:lets|let us|let|s|is) )?chat(?: please)?$',
  ).hasMatch(normalized);
}

class PhoneTurnEngine
    implements PetTurnEngine, PetReactionSink, PetConversationLifecycle {
  PhoneTurnEngine({
    required Future<LocalVad> Function() openVad,
    required LocalAsr asr,
    required LocalTts tts,
    required OpenRouterDecisionClient llm,
    required Future<String> Function() readApiKey,
    this.allowRest = false,
    this.personality = 'Kiwi is a small, curious robot companion. Use short, playful, slightly quirky robot-like wording.',
  }) : _openVad = openVad,
       _asr = asr,
       _tts = tts,
       _llm = llm,
       _readApiKey = readApiKey;

  final Future<LocalVad> Function() _openVad;
  final LocalAsr _asr;
  void Function(PetDecision decision)? _reactionSink;
  final LocalTts _tts;
  final OpenRouterDecisionClient _llm;
  final Future<String> Function() _readApiKey;
  final bool allowRest;
  final String personality;

  LocalVad? _vad;
  int _generation = 0;
  bool _closed = false, _turning = false, _starting = false;
  bool _inConversation = false, _endCaptureRequested = false;
  @override
  bool get endCaptureRequested => _endCaptureRequested;
  final List<ConversationMessage> _history = [];
  (String, String, bool)? _pendingSpeech;

  /// Native jobs can outlive cancellation. Do not replace this engine while
  /// one is still running, even after the UI has stopped the host.
  bool get hasInFlight =>
      _starting ||
      _turning ||
      _asr.busy ||
      _tts.busy ||
      _asr.workerStartFailed ||
      _tts.workerStartFailed;

  @override
  bool get canListen => !_closed && !hasInFlight;

  @override
  Future<void> startTurn() async {
    if (!canListen || _vad != null) throw StateError('Engine is unavailable.');
    final generation = _generation;
    _endCaptureRequested = false;
    _starting = true;
    try {
      final vad = await _openVad();
      if (_closed || generation != _generation) {
        await vad.close();
        throw const _TurnAborted();
      }
      _vad = vad;
    } finally {
      _starting = false;
    }
  }

  @override
  Future<TurnFrameResult> addFrame(Uint8List frame) async {
    final vad = _vad;
    if (_closed || vad == null || _turning) {
      throw StateError('Engine is unavailable.');
    }
    final generation = _generation;
    final result = await vad.addFrame(frame);
    if (_closed || generation != _generation) throw const _TurnAborted();
    final pcm = result.completedPcm;
    if (pcm == null) {
      return TurnFrameResult.pending(speechDetected: result.speechDetected);
    }
    _vad = null;
    await vad.close();
    if (_closed || generation != _generation) throw const _TurnAborted();
    var consumed = false;
    return TurnFrameResult.completed(() {
      if (consumed) throw StateError('Turn already processed.');
      consumed = true;
      return _process(pcm, generation);
    });
  }

  Future<Uint8List?> _process(Uint8List pcm, int generation) async {
    if (_closed || generation != _generation) return null;
    _turning = true;
    try {
      final sw = Stopwatch()..start();
      final transcript = await _asr.transcribe(pcm);
      // User-enabled local diagnostics: log recognized speech, not raw audio.
      debugPrint('KIWI_ASR: ${transcript.replaceAll(RegExp(r"[\r\n]"), " ")}');
      debugPrint(
        'KIWI_TURN: asr ${sw.elapsedMilliseconds}ms chars=${transcript.trim().length}',
      );
      if (_closed || generation != _generation) return null;
      if (transcript.trim().isEmpty) {
        debugPrint('KIWI_TURN: asr empty');
        return null;
      }
      final key = await _readApiKey();
      if (_closed || generation != _generation) return null;
      final trigger = !_inConversation && isChatTrigger(transcript);
      debugPrint(
        'KIWI_TURN: chat_trigger=$trigger conversation=$_inConversation',
      );
      final decision = await _llm.decide(
        apiKey: key,
        finalTranscript: transcript,
        allowRest: allowRest,
        allowSpeech: _inConversation || trigger,
        inConversation: _inConversation,
        forceConversationStart: trigger,
        history: _inConversation ? List.of(_history) : const [],
        personality: personality,
      );
      debugPrint(
        'KIWI_TURN: llm ${sw.elapsedMilliseconds}ms '
        'decision=${decision.name} text=${decision.text != null}',
      );
      if (_closed || generation != _generation) return null;
      _reactionSink?.call(decision);
      if (decision.name == 'end_conversation') {
        resetConversation();
        _endCaptureRequested = true;
        return null;
      }
      if (decision.text == null) return null;
      final audio = await _tts.synthesize(decision);
      debugPrint(
        'KIWI_TURN: tts ${sw.elapsedMilliseconds}ms bytes=${audio.length}',
      );
      if (_closed || generation != _generation) return null;
      _pendingSpeech = (
        transcript.trim(),
        decision.text!,
        decision.name == 'start_conversation',
      );
      return audio;
    } finally {
      _turning = false;
    }
  }

  @override
  void setReactionSink(void Function(PetDecision decision)? sink) {
    _reactionSink = sink;
  }

  @override
  void speechCompleted(bool completed) {
    final pending = _pendingSpeech;
    _pendingSpeech = null;
    if (!completed || pending == null) return;
    if (pending.$3) {
      _history.clear();
      _inConversation = true;
    }
    if (_inConversation) {
      _history.add(ConversationMessage('user', pending.$1));
      _history.add(ConversationMessage('assistant', pending.$2));
      while (_history.length > 8) {
        _history.removeRange(0, 2);
      }
    }
  }

  @override
  void resetConversation() {
    _inConversation = false;
    _history.clear();
    _pendingSpeech = null;
  }

  @override
  Future<void> cancelTurn() async {
    _pendingSpeech = null;
    _generation++;
    _asr.cancel();
    _llm.cancel();
    _tts.cancel();
    final vad = _vad;
    _vad = null;
    await vad?.close();
  }

  @override
  Future<void> close() async {
    _closed = true;
    resetConversation();
    await cancelTurn();
    _asr.close();
    _llm.close();
    _tts.close();
  }
}

class _TurnAborted implements Exception {
  const _TurnAborted();
}
