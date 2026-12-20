// Public constructor parameter names intentionally differ from private fields.
// ignore_for_file: prefer_initializing_formals

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';

import 'local_asr.dart';
import 'local_tts.dart';
import 'local_vad.dart';
import 'openrouter.dart';
import 'turn_engine.dart';
import 'whisper_shadow.dart';

/// Real on-phone pipeline: one VAD session, then ASR, one validated OpenRouter
/// decision and phone TTS. No partial transcript or model output reaches the
/// device, and a cancelled or superseded turn never produces speech.
/// The device wake phrase may be omitted from ASR. Gate speech on the actual
/// chat phrase even when a direct request includes a topic. Reject obvious
/// negation and explicitly quoted mentions before consulting the model.
bool isChatTrigger(String transcript) {
  final raw = transcript.toLowerCase().replaceAll('’', "'");
  if (RegExp(r'''["“][^"”]*\b(?:let'?s|let us)\s+chat\b[^"”]*["”]''')
          .hasMatch(raw) ||
      RegExp(r'''(?:^|\s)'(?:let'?s|let us)\s+chat'(?=\s|[.,!?]|$)''')
          .hasMatch(raw)) {
    return false;
  }
  final normalized = raw
      .replaceAll("'", '')
      .replaceAll(RegExp(r'[^a-z0-9]+'), ' ')
      .trim()
      .replaceAll(RegExp(r'\s+'), ' ');
  final phrase = RegExp(r'\b(?:lets|let us) chat\b').firstMatch(normalized);
  if (phrase != null) {
    final prefix = normalized.substring(0, phrase.start);
    if (RegExp(
      r'\b(?:dont|not|never|avoid|without|stop|quote|quoted|if|hypothetically)\b',
    ).hasMatch(prefix)) {
      return false;
    }
    final suffix = normalized.substring(phrase.end).trimLeft();
    if (RegExp(r'^(?:tomorrow|later|next week|someday)\b').hasMatch(suffix)) {
      return false;
    }
    return true;
  }
  // Preserve short wake-following commands already supported on the device.
  return RegExp(r'^(?:hi stack chan )?(?:(?:let|s|is) )?chat(?: please)?$')
      .hasMatch(normalized);
}

class PhoneTurnEngine
    implements
        PetTurnEngine,
        PetReactionSink,
        PetConversationLifecycle,
        PetCapabilitySink,
        PetSpeechHandoffSink,
        PetStreamingSpeechSink {
  PhoneTurnEngine({
    required Future<LocalVad> Function() openVad,
    required LocalAsr asr,
    required LocalTts tts,
    required OpenRouterDecisionClient llm,
    required Future<String> Function() readApiKey,
    WhisperShadow? whisperShadow,
    WhisperShadow? whisperPrimary,
    this.allowRest = false,
    // Streaming is the normal path when the device advertises it. The flag
    // remains as a deterministic rollback to complete-PCM speech_v1.
    this.streamingEnabled = true,
    this.personality = 'Kiwi is a small, curious robot companion. Use short, playful, slightly quirky robot-like wording.',
  }) : _openVad = openVad,
       _asr = asr,
       _tts = tts,
       _llm = llm,
       _readApiKey = readApiKey,
       _whisperShadow = whisperShadow,
       _whisperPrimary = whisperPrimary,
       _restSupported = allowRest;

  final Future<LocalVad> Function() _openVad;
  final LocalAsr _asr;
  void Function(PetDecision decision)? _reactionSink;
  void Function()? _speechHandoff;
  bool Function(SpeechPcmSource source)? _streamingSpeechSink;
  final LocalTts _tts;
  final OpenRouterDecisionClient _llm;
  final Future<String> Function() _readApiKey;
  final WhisperShadow? _whisperShadow;
  final WhisperShadow? _whisperPrimary;
  final bool allowRest, streamingEnabled;
  bool _restSupported, _streamingSupported = false;
  final String personality;

  LocalVad? _vad;
  int _generation = 0, _turnId = 0;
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
      (_whisperPrimary?.busy ?? false) ||
      (_whisperPrimary?.failed ?? false) ||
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
      // Aggregate signal metrics only; never retain or log microphone samples.
      final samples = ByteData.sublistView(pcm);
      var squares = 0.0, peak = 0, clipped = 0;
      for (var i = 0; i < pcm.length; i += 2) {
        final sample = samples.getInt16(i, Endian.little).abs();
        squares += sample * sample;
        if (sample > peak) peak = sample;
        if (sample >= 32760) clipped++;
      }
      final count = pcm.length ~/ 2;
      if (count > 0) {
        debugPrint(
          'KIWI_AUDIO: duration_ms=${count * 1000 ~/ 16000} '
          'rms=${math.sqrt(squares / count).round()} peak=$peak '
          'clipped_samples=$clipped',
        );
      }
      final turnId = ++_turnId;
      final shadow = _whisperShadow;
      if (shadow != null && !shadow.busy) {
        unawaited(_compareWhisper(shadow, pcm, generation, turnId));
      } else if (shadow != null) {
        debugPrint('KIWI_WHISPER: turn=$turnId skipped_busy');
      }
      final primary = _whisperPrimary;
      final transcript = primary == null
          ? await _asr.transcribe(pcm)
          : await primary.compare(pcm);
      if (transcript == null) {
        throw StateError('Whisper is unavailable or cancelled.');
      }
      if (_closed || generation != _generation) return null;
      // User-enabled local diagnostics: log recognized speech, not raw audio.
      debugPrint(
        'KIWI_ASR: turn=$turnId ${transcript.replaceAll(RegExp(r"[\r\n]"), " ")}',
      );
      debugPrint(
        'KIWI_TURN: asr ${sw.elapsedMilliseconds}ms chars=${transcript.trim().length} '
        'engine=${primary == null ? 'zipformer' : 'whisper-base-en'}',
      );
      if (_closed || generation != _generation) return null;
      if (transcript.trim().isEmpty) {
        debugPrint('KIWI_TURN: asr empty');
        return null;
      }
      final asrMs = sw.elapsedMilliseconds;
      final key = await _readApiKey();
      if (_closed || generation != _generation) return null;
      final trigger = !_inConversation && isChatTrigger(transcript);
      debugPrint(
        'KIWI_TURN: chat_trigger=$trigger conversation=$_inConversation',
      );
      final decision = await _llm.decide(
        apiKey: key,
        finalTranscript: transcript,
        allowRest: _restSupported,
        allowSpeech: _inConversation || trigger,
        inConversation: _inConversation,
        history: _inConversation ? List.of(_history) : const [],
        personality: personality,
      );
      final llmDoneMs = sw.elapsedMilliseconds;
      debugPrint(
        'KIWI_TURN: llm ${llmDoneMs}ms '
        'decision=${decision.name} text=${decision.text != null}',
      );
      debugPrint(
        'KIWI_TIMING: asr_ms=$asrMs decision_after_asr_ms=${llmDoneMs - asrMs}',
      );
      if (_closed || generation != _generation) return null;
      _reactionSink?.call(decision);
      if (decision.name == 'enter_rest') {
        resetConversation();
        return null;
      }
      if (decision.name == 'end_conversation') {
        resetConversation();
        _endCaptureRequested = true;
        return null;
      }
      if (decision.text == null) return null;
      final streamSink = _streamingSpeechSink;
      if (streamingEnabled && _streamingSupported && streamSink != null) {
        _pendingSpeech = (
          transcript.trim(),
          decision.text!,
          decision.name == 'start_conversation',
        );
        if (streamSink(() => _tts.synthesizePcmChunks(decision))) {
          _speechHandoff?.call();
          return null;
        }
        _pendingSpeech = null;
      }
      // Validation is complete; stop capture while synthesis runs. Audio is
      // still withheld until stream.stop and matching speech.ready.
      _speechHandoff?.call();
      final audio = await _tts.synthesize(decision);
      debugPrint(
        'KIWI_TURN: tts ${sw.elapsedMilliseconds}ms bytes=${audio.length}',
      );
      debugPrint(
        'KIWI_TIMING: tts_ms=${sw.elapsedMilliseconds - llmDoneMs} pcm_bytes=${audio.length}',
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

  Future<void> _compareWhisper(
    WhisperShadow shadow,
    Uint8List pcm,
    int generation,
    int turnId,
  ) async {
    final timer = Stopwatch()..start();
    try {
      final transcript = await shadow.compare(pcm);
      if (_closed || generation != _generation || transcript == null) return;
      debugPrint(
        'KIWI_WHISPER: turn=$turnId ${transcript.replaceAll(RegExp(r"[\r\n]"), " ")}',
      );
      debugPrint(
        'KIWI_TIMING: turn=$turnId whisper_shadow_ms=${timer.elapsedMilliseconds}',
      );
    } on Object catch (error) {
      debugPrint('KIWI_WHISPER: comparison failed ${error.runtimeType}');
    }
  }

  @override
  void setSpeechHandoff(void Function()? callback) {
    _speechHandoff = callback;
  }

  @override
  void setStreamingSpeechSink(bool Function(SpeechPcmSource source)? callback) {
    _streamingSpeechSink = callback;
  }

  @override
  void setCapabilities(Set<String> capabilities) {
    _restSupported = capabilities.contains('rest');
    _streamingSupported =
        capabilities.contains('speech_v1') &&
        capabilities.contains('speech_stream_v1');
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
    _whisperShadow?.cancel();
    _whisperPrimary?.cancel();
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
    _whisperShadow?.close();
    _whisperPrimary?.close();
    _llm.close();
    _tts.close();
  }
}

class _TurnAborted implements Exception {
  const _TurnAborted();
}
