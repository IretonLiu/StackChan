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

/// Whisper emits bracketed non-speech annotations such as "(coughing)" or
/// "[BLANK_AUDIO]". An active conversation must not send these to the speech
/// provider or trigger an extra spoken reply.
bool isNonSpeechAnnotation(String transcript) {
  final value = transcript.trim();
  if (value.length < 3 || value.length > 64) return false;
  final open = value.codeUnitAt(0), close = value.codeUnitAt(value.length - 1);
  if (!((open == 40 && close == 41) || (open == 91 && close == 93))) {
    return false;
  }
  final inner = value.substring(1, value.length - 1).trim();
  return inner.isNotEmpty &&
      inner.length <= 60 &&
      !inner.contains(RegExp(r'[()\[\]]'));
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
    OpenRouterSpeechClient? speechLlm,
    required Future<String> Function() readApiKey,
    WhisperShadow? whisperShadow,
    WhisperShadow? whisperPrimary,
    this.allowRest = false,
    // Streaming is the normal path when the device advertises it. The flag
    // remains as a deterministic rollback to complete-PCM speech_v1.
    this.streamingEnabled = true,
    this.personality = defaultKiwiPersonality,
  }) : _openVad = openVad,
       _asr = asr,
       _tts = tts,
       _llm = llm,
       _speechLlm = speechLlm,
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
  final OpenRouterSpeechClient? _speechLlm;
  final Future<String> Function() _readApiKey;
  final WhisperShadow? _whisperShadow;
  final WhisperShadow? _whisperPrimary;
  final bool allowRest, streamingEnabled;
  // Direct users retain the legacy default; negotiated sessions explicitly
  // disable speech unless the device advertises playback support.
  bool _restSupported, _streamingSupported = false, _speechSupported = true;
  final String personality;

  LocalVad? _vad;
  int _generation = 0, _turnId = 0;
  bool _closed = false, _turning = false, _starting = false;
  bool _prewarming = false;
  bool _inConversation = false, _endCaptureRequested = false;
  @override
  bool get endCaptureRequested => _endCaptureRequested;
  final List<ConversationMessage> _history = [];
  (String, String, bool)? _pendingSpeech;
  PetDecision? _deferredAfterSpeech;
  int _actionRequests = 0;
  bool _speechPipelineActive = false;
  StreamController<String>? _speechClauses;
  StreamSubscription<String>? _speechTextSubscription;

  /// Native jobs can outlive cancellation. Do not replace this engine while
  /// one is still running, even after the UI has stopped the host.
  bool get hasInFlight =>
      _starting ||
      _turning ||
      _actionRequests > 0 ||
      _asr.busy ||
      _tts.busy ||
      _asr.workerStartFailed ||
      (_whisperPrimary?.busy ?? false) ||
      (_whisperPrimary?.failed ?? false) ||
      _tts.workerStartFailed;

  @override
  bool get canListen => !_closed && !hasInFlight;

  Future<void> _prewarmProviders() async {
    if (_closed || _prewarming) return;
    _prewarming = true;
    try {
      final key = await _readApiKey();
      if (_closed || key.isEmpty) return;
      Future<void> warm(Future<void> Function() call) async {
        try {
          await call();
        } on Object {
          // Prewarm is optional; normal request handling reports failures.
        }
      }

      await Future.wait([
        warm(() => _llm.prewarm(key)),
        if (_speechLlm != null) warm(() => _speechLlm.prewarm(key)),
      ]);
    } on Object {
      // Key lookup failures are reported by the normal turn flow.
    } finally {
      _prewarming = false;
    }
  }

  @override
  Future<void> startTurn() async {
    if (!canListen || _vad != null) throw StateError('Engine is unavailable.');
    final generation = _generation;
    _endCaptureRequested = false;
    _starting = true;
    // Overlap provider TLS/HTTP setup with wake capture; best effort, sends
    // no transcript. Speech and action transports are prewarmed separately.
    unawaited(_prewarmProviders());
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
      if (isNonSpeechAnnotation(transcript)) {
        debugPrint('KIWI_TURN: ignored non-speech annotation');
        return null;
      }
      final asrMs = sw.elapsedMilliseconds;
      final key = await _readApiKey();
      if (_closed || generation != _generation) return null;
      final trigger = !_inConversation && isChatTrigger(transcript);
      debugPrint(
        'KIWI_TURN: chat_trigger=$trigger conversation=$_inConversation',
      );
      final history = _inConversation
          ? List.of(_history)
          : const <ConversationMessage>[];
      final speechLlm = _speechLlm;
      if (speechLlm == null) {
        final decision = await _llm.decide(
          apiKey: key,
          finalTranscript: transcript,
          allowRest: _restSupported,
          allowSpeech: _speechSupported && (_inConversation || trigger),
          inConversation: _inConversation,
          history: history,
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
        return await _deliverSpeech(
          transcript,
          decision,
          startConversation: decision.name == 'start_conversation',
          sw: sw,
          llmDoneMs: llmDoneMs,
          generation: generation,
        );
      }
      final wantsSpeech = _speechSupported && (_inConversation || trigger);
      final actionFuture = _llm.decideAction(
        apiKey: key,
        finalTranscript: transcript,
        allowRest: _restSupported,
        inConversation: _inConversation,
        history: history,
      );
      if (!wantsSpeech) {
        final decision = await actionFuture;
        if (_closed || generation != _generation) return null;
        debugPrint(
          'KIWI_TURN: action ${sw.elapsedMilliseconds}ms decision=${decision.name}',
        );
        debugPrint(
          'KIWI_TIMING: asr_ms=$asrMs decision_after_asr_ms=${sw.elapsedMilliseconds - asrMs}',
        );
        _applyAction(decision, speechActive: false);
        return null;
      }
      _actionRequests++;
      _speechPipelineActive = true;
      final trackedAction = actionFuture.whenComplete(() {
        if (_actionRequests > 0) _actionRequests--;
      });
      unawaited(
        trackedAction.then<void>(
          (decision) {
            if (_closed || generation != _generation) return;
            debugPrint(
              'KIWI_TURN: action ${sw.elapsedMilliseconds}ms decision=${decision.name}',
            );
            _applyAction(decision, speechActive: _speechPipelineActive);
          },
          onError: (Object error, StackTrace _) {
            if (!_closed && generation == _generation) {
              debugPrint('KIWI_TURN: action failed ${error.runtimeType}');
            }
          },
        ),
      );
      if (_tts.usesPocket) {
        final parts = <String>[];
        final speechDone = Completer<String>();
        speechDone.future.ignore();
        var firstContentLogged = false;
        final speechStartMs = sw.elapsedMilliseconds;
        late final StreamSubscription<String> subscription;
        subscription = speechLlm
            .streamText(
              apiKey: key,
              finalTranscript: transcript,
              inConversation: _inConversation,
              history: history,
              personality: personality,
            )
            .listen(
              (delta) {
                if (_closed || generation != _generation) return;
                parts.add(delta);
                _pendingSpeech = (
                  transcript.trim(),
                  parts.join().trim(),
                  trigger,
                );
                if (!firstContentLogged) {
                  firstContentLogged = true;
                  debugPrint(
                    'KIWI_TIMING: speech_first_content_after_asr_ms=${sw.elapsedMilliseconds - asrMs}',
                  );
                }
              },
              onError: (Object error, StackTrace stack) {
                if (_closed || generation != _generation) return;
                if (!speechDone.isCompleted) {
                  speechDone.completeError(error, stack);
                }
                _speechPipelineActive = false;
                debugPrint('KIWI_TURN: speech failed ${error.runtimeType}');
                _releaseDeferredAction();
              },
              onDone: () {
                if (identical(_speechTextSubscription, subscription)) {
                  _speechTextSubscription = null;
                }
                final fullText = normalizeSpeechText(parts.join());
                if (!speechDone.isCompleted) speechDone.complete(fullText);
                _pendingSpeech = (transcript.trim(), fullText, trigger);
                debugPrint(
                  'KIWI_TURN: speech stream_done_ms=${sw.elapsedMilliseconds} words=${RegExp(r"\S+").allMatches(fullText).length} engine=pocket',
                );
              },
              cancelOnError: true,
            );
        _speechTextSubscription = subscription;
        final streamSink = _streamingSpeechSink;
        if (streamingEnabled && _streamingSupported && streamSink != null) {
          _pendingSpeech = (transcript.trim(), '', trigger);
          if (streamSink(
            () => _tts.synthesizePcmTextStream(speechDone.future),
          )) {
            _speechHandoff?.call();
            return null;
          }
          _pendingSpeech = null;
        }
        // Complete-PCM compatibility fallback waits for the bounded speech
        // response, then synthesizes it as one complete Pocket TTS utterance.
        try {
          final speechText = await speechDone.future;
          if (_closed || generation != _generation) return null;
          final decision = PetDecision.speakReply(speechText);
          _speechHandoff?.call();
          final audio = await _tts.synthesize(decision);
          debugPrint(
            'KIWI_TURN: speech fallback_ms=${sw.elapsedMilliseconds - speechStartMs} chars=${speechText.length} engine=pocket',
          );
          if (_closed || generation != _generation) return null;
          _pendingSpeech = (transcript.trim(), speechText, trigger);
          return audio;
        } on Object {
          // Provider or synthesis failure must reach the session boundary,
          // after releasing any action deferred for this speech.
          if (!_closed && generation == _generation) {
            _speechPipelineActive = false;
            _releaseDeferredAction();
          }
          rethrow;
        }
      }
      final clauses = StreamController<String>();
      _speechClauses = clauses;
      final parts = <String>[];
      final speechDone = Completer<void>();
      var firstClauseLogged = false;
      final speechStartMs = sw.elapsedMilliseconds;
      late final StreamSubscription<String> subscription;
      subscription = speechLlm
          .streamClauses(
            apiKey: key,
            finalTranscript: transcript,
            inConversation: _inConversation,
            history: history,
            personality: personality,
          )
          .listen(
            (clause) {
              if (_closed || generation != _generation) return;
              parts.add(clause);
              if (!clauses.isClosed) clauses.add(clause);
              _pendingSpeech = (transcript.trim(), parts.join(' '), trigger);
              if (!firstClauseLogged) {
                firstClauseLogged = true;
                debugPrint(
                  'KIWI_TIMING: speech_first_clause_after_asr_ms=${sw.elapsedMilliseconds - asrMs}',
                );
                debugPrint(
                  'KIWI_TURN: speech first_clause_ms=${sw.elapsedMilliseconds} words=${RegExp(r"\S+").allMatches(clause).length}',
                );
              }
            },
            onError: (Object error, StackTrace stack) {
              if (_closed || generation != _generation) return;
              if (!clauses.isClosed) {
                clauses.addError(error, stack);
                unawaited(clauses.close());
              }
              if (!speechDone.isCompleted) {
                speechDone.completeError(error, stack);
              }
              _speechPipelineActive = false;
              debugPrint('KIWI_TURN: speech failed ${error.runtimeType}');
              _releaseDeferredAction();
            },
            onDone: () {
              if (identical(_speechTextSubscription, subscription)) {
                _speechTextSubscription = null;
              }
              if (identical(_speechClauses, clauses)) _speechClauses = null;
              if (!clauses.isClosed) unawaited(clauses.close());
              if (!speechDone.isCompleted) speechDone.complete();
              debugPrint(
                'KIWI_TURN: speech stream_done_ms=${sw.elapsedMilliseconds} words=${RegExp(r"\S+").allMatches(parts.join(' ')).length}',
              );
            },
            cancelOnError: true,
          );
      _speechTextSubscription = subscription;
      final streamSink = _streamingSpeechSink;
      if (streamingEnabled && _streamingSupported && streamSink != null) {
        _pendingSpeech = (transcript.trim(), '', trigger);
        if (streamSink(() => _tts.synthesizePcmClauseStream(clauses.stream))) {
          _speechHandoff?.call();
          return null;
        }
        _pendingSpeech = null;
      }
      // Complete-PCM compatibility fallback waits for the bounded speech
      // clauses, then synthesizes the complete reply as before.
      try {
        await speechDone.future;
        if (_closed || generation != _generation) return null;
        final speechText = parts.join(' ');
        final decision = PetDecision.speakReply(speechText);
        _speechHandoff?.call();
        final audio = await _tts.synthesize(decision);
        debugPrint(
          'KIWI_TURN: speech fallback_ms=${sw.elapsedMilliseconds - speechStartMs} chars=${speechText.length}',
        );
        if (_closed || generation != _generation) return null;
        _pendingSpeech = (transcript.trim(), speechText, trigger);
        return audio;
      } on Object {
        // Provider or synthesis failure must reach the session boundary,
        // after releasing any action deferred for this speech.
        if (!_closed && generation == _generation) {
          _releaseDeferredAction();
        }
        rethrow;
      }
    } finally {
      _turning = false;
    }
  }

  Future<Uint8List?> _deliverSpeech(
    String transcript,
    PetDecision decision, {
    required bool startConversation,
    required Stopwatch sw,
    required int llmDoneMs,
    required int generation,
  }) async {
    final streamSink = _streamingSpeechSink;
    if (streamingEnabled && _streamingSupported && streamSink != null) {
      _pendingSpeech = (transcript.trim(), decision.text!, startConversation);
      final source = _tts.usesPocket
          ? () => _tts.synthesizePcmTextStream(Future.value(decision.text!))
          : () => _tts.synthesizePcmChunks(decision);
      if (streamSink(source)) {
        _speechHandoff?.call();
        return null;
      }
      _pendingSpeech = null;
    }
    // The speech branch is validated independently of any action request.
    _speechHandoff?.call();
    final audio = await _tts.synthesize(decision);
    debugPrint(
      'KIWI_TURN: tts ${sw.elapsedMilliseconds}ms bytes=${audio.length}',
    );
    debugPrint(
      'KIWI_TIMING: tts_ms=${sw.elapsedMilliseconds - llmDoneMs} pcm_bytes=${audio.length}',
    );
    if (_closed || generation != _generation) return null;
    _pendingSpeech = (transcript.trim(), decision.text!, startConversation);
    return audio;
  }

  void _applyAction(PetDecision decision, {required bool speechActive}) {
    if ({'enter_rest', 'end_conversation'}.contains(decision.name) &&
        speechActive) {
      _deferredAfterSpeech = decision;
      return;
    }
    if (decision.name == 'enter_rest') {
      resetConversation();
      _reactionSink?.call(decision);
    } else if (decision.name == 'end_conversation') {
      resetConversation();
      _endCaptureRequested = true;
      _reactionSink?.call(decision);
    } else {
      _reactionSink?.call(decision);
    }
  }

  void _releaseDeferredAction() {
    final deferred = _deferredAfterSpeech;
    _deferredAfterSpeech = null;
    if (deferred != null && !_closed) {
      _applyAction(deferred, speechActive: false);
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
    _speechSupported = capabilities.contains('speech_v1');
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
    _cancelSpeechSource();
    final pending = _pendingSpeech;
    _pendingSpeech = null;
    _speechPipelineActive = false;
    if (completed && pending != null) {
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
    _releaseDeferredAction();
  }

  void _cancelSpeechSource() {
    final subscription = _speechTextSubscription;
    _speechTextSubscription = null;
    if (subscription != null) {
      unawaited(subscription.cancel().catchError((Object _) {}));
    }
    final clauses = _speechClauses;
    _speechClauses = null;
    if (clauses != null && !clauses.isClosed) {
      unawaited(clauses.close());
    }
  }

  @override
  void resetConversation() {
    _cancelSpeechSource();
    _inConversation = false;
    _history.clear();
    _pendingSpeech = null;
    _deferredAfterSpeech = null;
    _speechPipelineActive = false;
  }

  @override
  Future<void> cancelTurn() async {
    _pendingSpeech = null;
    _deferredAfterSpeech = null;
    _speechPipelineActive = false;
    _cancelSpeechSource();
    _generation++;
    _asr.cancel();
    _whisperShadow?.cancel();
    _whisperPrimary?.cancel();
    _llm.cancel();
    _speechLlm?.cancel();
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
    _speechLlm?.close();
    _tts.close();
  }
}

class _TurnAborted implements Exception {
  const _TurnAborted();
}
