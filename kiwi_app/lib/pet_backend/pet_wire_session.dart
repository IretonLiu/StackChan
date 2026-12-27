import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'speech_delivery.dart';
import 'openrouter.dart';
import 'strict_json.dart';
import 'turn_engine.dart';

/// Experimental device session. Socket input remains responsive while ASR,
/// OpenRouter and TTS run. All queues are bounded, and no PCM is sent until
/// the pet has stopped capture and explicitly replied speech.ready.
class PetWireSession {
  PetWireSession({
    required this.socket,
    required this.deviceId,
    required this.engine,
    required this.isAuthorized,
    required this.validHello,
    required this.onPresence,
    required this.onDeviceState,
    this.onActivity,
    this.experimentalLeadWait = const bool.fromEnvironment(
      'KIWI_EXPERIMENTAL_STREAM_LEAD_WAIT',
      defaultValue: true,
    ),
    this.streamStartupBufferMillis = const int.fromEnvironment(
      'KIWI_TTS_STARTUP_BUFFER_MS',
      defaultValue: 400,
    ),
    this.streamTargetLeadMillis = const int.fromEnvironment(
      'KIWI_STREAM_TARGET_LEAD_MS',
      defaultValue: 400,
    ),
  }) {
    if (streamStartupBufferMillis < 0 || streamStartupBufferMillis > 1000) {
      throw ArgumentError('Invalid stream startup buffer.');
    }
    if (streamTargetLeadMillis < 0 || streamTargetLeadMillis > 1000) {
      throw ArgumentError('Invalid stream target lead.');
    }
  }
  final WebSocket socket;
  final String deviceId;
  final PetTurnEngine engine;
  final bool Function() isAuthorized;
  final bool Function(Map<String, dynamic>) validHello;
  final void Function(bool) onPresence;
  final void Function(String) onDeviceState;
  final void Function(String)? onActivity;
  final bool experimentalLeadWait;
  final int streamStartupBufferMillis;
  final int streamTargetLeadMillis;
  final Queue<Uint8List> _frames = Queue();
  StreamSubscription<dynamic>? _subscription;
  final Completer<void> _done = Completer<void>();
  Future<void> get done => _done.future;
  Timer? _helloTimer,
      _helloDelay,
      _heartbeat,
      _stopTimer,
      _speechTimer,
      _restTimer;
  final Stopwatch _clock = Stopwatch()..start();
  Stopwatch? _responseTiming;
  bool _speechOnsetLogged = false;
  final List<int> _reports = [];
  final Set<String> _pendingIntents = {};
  final Map<String, Completer<String>> _uiIntents = {};
  int _lastUiIntentMs = -2000;
  Set<String> _caps = {};
  bool _closed = false,
      _negotiated = false,
      _capturing = false,
      _vadReady = false;
  bool _pumping = false,
      _stopping = false,
      _captureStopped = false,
      _processing = false,
      _pendingRest = false;
  int _generation = 0, _lastRefill = 0, _turnFrames = 0, _lastSpeechMs = 0;
  int _captureStartMs = 0;
  static const _idleTimeoutMs = 60000;
  double _tokens = 50;
  Uint8List? _preparedPcm;
  SpeechDelivery? _speech;
  SpeechPcmSource? _preparedStream, _streamSource;
  SpeechStreamDelivery? _streamSpeech;
  Completer<void>? _streamReady;
  StreamSubscription<Uint8List>? _streamSubscription;

  void start() {
    _subscription = socket.listen(
      _message,
      onDone: _cleanup,
      onError: (Object _) => _cleanup(),
      cancelOnError: true,
    );
    if (engine is PetReactionSink) {
      (engine as PetReactionSink).setReactionSink(_expressReaction);
    }
    if (engine is PetSpeechHandoffSink) {
      (engine as PetSpeechHandoffSink).setSpeechHandoff(() {
        if (!_closed &&
            _capturing &&
            _processing &&
            _caps.contains('speech_v1')) {
          debugPrint(
            'KIWI_TIMING: speech_handoff_ms=${_responseTiming?.elapsedMilliseconds ?? -1}',
          );
          _endCapture('speech', cancelEngine: false);
        }
      });
    }
    if (engine is PetStreamingSpeechSink) {
      (engine as PetStreamingSpeechSink).setStreamingSpeechSink((source) {
        if (_closed ||
            !_negotiated ||
            !_capturing ||
            !_processing ||
            !_caps.contains('speech_v1') ||
            !_caps.contains('speech_stream_v1') ||
            _preparedStream != null ||
            _speech != null ||
            _streamSpeech != null) {
          return false;
        }
        _preparedStream = source;
        return true;
      });
    }
    _helloTimer = Timer(
      const Duration(seconds: 10),
      () => _fail(WebSocketStatus.protocolError),
    );
    // Sent just after the upgrade response on purpose. The device's WS client
    // keeps bytes that arrived together with the 101 in an internal buffer but
    // polls the socket before draining them, so a coalesced hello.ack is never
    // parsed. A short delay puts the frame in its own segment.
    _helloDelay = Timer(const Duration(milliseconds: 120), () {
      _send({
        'type': 'hello.ack',
        'device_id': deviceId,
        'idle_timeout_seconds': 60,
      });
    });
  }

  /// Device expressions supported by the pet intent contract.
  static const _expressions = {
    'idle': 'idle',
    'happy': 'happy',
    'curious': 'alert',
    'startled': 'startled',
    'sleepy': 'sleepy',
    'sad': 'sad',
    'excited': 'happy',
    'angry': 'angry',
    'listening': 'alert',
    'thinking': 'alert',
  };

  bool get supportsExpressions =>
      _negotiated && !_closed && isAuthorized() && _caps.contains('express');

  /// Request one bounded expression over the existing authenticated session.
  /// A `started` acknowledgement means accepted, not physically completed.
  Future<String> requestExpression(String name) async {
    if (!_negotiated ||
        _closed ||
        !isAuthorized() ||
        socket.readyState != WebSocket.open) {
      return 'unavailable';
    }
    if (!_caps.contains('express') || !{'happy', 'alert'}.contains(name)) {
      return 'unsupported';
    }
    if (_capturing ||
        _processing ||
        _stopping ||
        _speech != null ||
        _streamSpeech != null ||
        _pendingRest ||
        _uiIntents.isNotEmpty ||
        _clock.elapsedMilliseconds - _lastUiIntentMs < 2000 ||
        _pendingIntents.length >= 16) {
      return 'busy';
    }
    _lastUiIntentMs = _clock.elapsedMilliseconds;
    final random = Random.secure();
    final id = List.generate(
      8,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    final result = Completer<String>();
    _pendingIntents.add(id);
    _uiIntents[id] = result;
    _send({
      'type': 'pet.intent',
      'version': 2,
      'id': id,
      'ttl_ms': 3000,
      'expression': {'name': name, 'duration_ms': 2000},
    });
    try {
      return await result.future.timeout(
        const Duration(seconds: 4),
        onTimeout: () => 'timeout',
      );
    } finally {
      _uiIntents.remove(id);
      // Retain correlation for a late valid acknowledgement until session ends.
    }
  }

  /// Sends a validated non-verbal reaction when the model selects one.
  void _expressReaction(PetDecision decision) {
    if (decision.name == 'enter_rest') {
      if (_caps.contains('rest') && !_closed) {
        _pendingRest = true;
        if (_capturing && !_processing) {
          _endCapture('rest', cancelEngine: false);
        } else if (!_capturing &&
            _captureStopped &&
            _speech == null &&
            _streamSpeech == null) {
          _tryPrepareSpeech();
        }
      }
      return;
    }
    if (decision.name == 'end_conversation') {
      final ending =
          engine is PetConversationLifecycle &&
          (engine as PetConversationLifecycle).endCaptureRequested;
      if (ending &&
          !_stopping &&
          !_capturing &&
          _captureStopped &&
          _speech == null &&
          _streamSpeech == null) {
        _endCapture('conversation_end', cancelEngine: false);
      } else if (ending && _capturing && !_processing) {
        _endCapture('conversation_end', cancelEngine: false);
      }
      return;
    }
    if (!_caps.contains('express')) return;
    final emotion = decision.emotion;
    if (emotion == null) return;
    final name = _expressions[emotion];
    if (name == null) return;
    final random = Random.secure();
    final id = List.generate(
      8,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    // Keep correlation bounded even if a device never acknowledges a command.
    if (_pendingIntents.length >= 16) {
      final removable = _pendingIntents.where(
        (id) => !_uiIntents.containsKey(id),
      );
      if (removable.isEmpty) return;
      _pendingIntents.remove(removable.first);
    }
    _pendingIntents.add(id);
    _send({
      'type': 'pet.intent',
      'version': 2,
      'id': id,
      // Values copied from the server's proven intent builder.
      'ttl_ms': 3000,
      'expression': {'name': name, 'duration_ms': 2000},
    });
    debugPrint('KIWI_TURN: expressed $name');
  }

  void _send(Map<String, Object> message) {
    if (_closed || !isAuthorized() || socket.readyState != WebSocket.open) {
      debugPrint(
        'KIWI_PET: send skipped type=${message['type']} '
        'closed=$_closed authorized=${isAuthorized()} '
        'readyState=${socket.readyState}',
      );
      return;
    }
    try {
      socket.add(jsonEncode(message));
      debugPrint('KIWI_PET: sent ${message['type']}');
    } on Object catch (error) {
      debugPrint('KIWI_PET: send failed ${error.runtimeType}');
      _fail(WebSocketStatus.goingAway);
    }
  }

  void _fail(int code) {
    if (_closed) return;
    _cleanup();
    unawaited(socket.close(code).catchError((Object _) {}));
  }

  void _message(dynamic message) {
    if (_closed || !isAuthorized()) {
      _fail(WebSocketStatus.policyViolation);
      return;
    }
    if (message is List<int>) {
      _audio(message);
      return;
    }
    if (message is! String || utf8.encode(message).length > 4096) {
      _fail(WebSocketStatus.unsupportedData);
      return;
    }
    Object? parsed;
    try {
      parsed = decodeStrictJson(message);
    } on FormatException {
      _fail(WebSocketStatus.invalidFramePayloadData);
      return;
    }
    if (parsed is! Map<String, dynamic> || parsed['type'] is! String) {
      _fail(WebSocketStatus.unsupportedData);
      return;
    }
    final type = parsed['type'];
    if (!_negotiated) {
      if (!validHello(parsed)) {
        _fail(WebSocketStatus.protocolError);
        return;
      }
      _negotiated = true;
      _caps = Set<String>.from(parsed['caps'] as List);
      if (engine is PetCapabilitySink) {
        (engine as PetCapabilitySink).setCapabilities(_caps);
      }
      _helloDelay?.cancel();
      _helloTimer?.cancel();
      onPresence(true);
      _send({'type': 'hello.ready', 'version': 2});
      if (_caps.contains('state_v1')) {
        _send({'type': 'state.request', 'version': 1});
      }
      _heartbeat = Timer.periodic(
        const Duration(seconds: 5),
        (_) => _send({'type': 'session.heartbeat'}),
      );
      return;
    }
    if (type == 'pet.state') {
      final state = parsed['state'];
      if (!_caps.contains('state_v1') ||
          !_keys(parsed, {'type', 'version', 'state'}) ||
          parsed['version'] is! int ||
          parsed['version'] != 1 ||
          !{'unknown', 'awake', 'sleeping', 'waking'}.contains(state)) {
        _fail(WebSocketStatus.unsupportedData);
        return;
      }
      final now = _clock.elapsedMilliseconds;
      _reports.removeWhere((value) => now - value >= 1000);
      if (_reports.length >= 4) {
        _fail(WebSocketStatus.policyViolation);
        return;
      }
      _reports.add(now);
      onDeviceState(state as String);
      return;
    }
    if (type == 'pet.intent_result') {
      final id = parsed['id'];
      if (!_keys(parsed, {'type', 'version', 'id', 'status'}) ||
          parsed['version'] != 2 ||
          id is! String ||
          !{
            'started',
            'busy',
            'invalid',
            'unsupported',
            'expired',
            'duplicate',
          }.contains(parsed['status']) ||
          !_pendingIntents.remove(id)) {
        _fail(WebSocketStatus.unsupportedData);
      } else {
        final pending = _uiIntents.remove(id);
        if (pending != null && !pending.isCompleted) {
          pending.complete(parsed['status'] as String);
        }
        if (_pendingRest) _tryPrepareSpeech();
      }
      return;
    }
    if (type == 'ping' && _keys(parsed, {'type'})) {
      _send({'type': 'pong'});
      return;
    }
    if (type == 'stream.start' &&
        _keys(parsed, {'type'}) &&
        !_capturing &&
        !_stopping &&
        _speech == null &&
        _streamSpeech == null) {
      _startCapture();
      return;
    }
    if (type == 'stream.stop' && _keys(parsed, {'type'}) && _stopping) {
      _stopTimer?.cancel();
      _stopTimer = null;
      _stopping = false;
      _captureStopped = true;
      _send({'type': 'stream.stopped'});
      _tryPrepareSpeech();
      return;
    }
    if (type == 'speech.ready' && _keys(parsed, {'type', 'id'})) {
      final stream = _streamSpeech;
      if (stream != null) {
        if (parsed['id'] is! String || _streamSource == null) {
          _fail(WebSocketStatus.unsupportedData);
          return;
        }
        try {
          stream.ready(parsed['id'] as String);
        } on StateError {
          _fail(WebSocketStatus.unsupportedData);
          return;
        }
        _speechTimer?.cancel();
        _speechTimer = Timer(
          const Duration(seconds: 28),
          () => _fail(WebSocketStatus.goingAway),
        );
        debugPrint(
          'KIWI_TIMING: speech_ready_ms=${_responseTiming?.elapsedMilliseconds ?? -1}',
        );
        onActivity?.call('speaking');
        // The producer starts during handoff so synthesis overlaps the device
        // handshake. No PCM is sent until this explicit ready signal completes.
        final ready = _streamReady;
        if (ready != null && !ready.isCompleted) ready.complete();
        return;
      }
      final delivery = _speech;
      if (delivery == null || parsed['id'] is! String) {
        _fail(WebSocketStatus.unsupportedData);
        return;
      }
      try {
        delivery.ready(parsed['id'] as String);
      } on StateError {
        _fail(WebSocketStatus.unsupportedData);
        return;
      }
      _speechTimer?.cancel();
      debugPrint(
        'KIWI_TIMING: speech_ready_ms=${_responseTiming?.elapsedMilliseconds ?? -1}',
      );
      onActivity?.call('speaking');
      unawaited(_sendAudio(delivery, _generation));
      return;
    }
    if (type == 'speech.done' && _keys(parsed, {'type', 'id', 'status'})) {
      final stream = _streamSpeech;
      if (stream != null) {
        if (parsed['id'] is! String || parsed['status'] is! String) {
          _fail(WebSocketStatus.unsupportedData);
          return;
        }
        try {
          stream.done(parsed['id'] as String, parsed['status'] as String);
        } on StateError {
          _fail(WebSocketStatus.unsupportedData);
          return;
        }
        _speechTimer?.cancel();
        debugPrint(
          'KIWI_TIMING: speech_done_ms=${_responseTiming?.elapsedMilliseconds ?? -1} status=${parsed['status']}',
        );
        _responseTiming = null;
        _streamSpeech = null;
        _streamSource = null;
        _streamReady = null;
        final subscription = _streamSubscription;
        _streamSubscription = null;
        if (subscription != null) {
          unawaited(subscription.cancel().catchError((Object _) {}));
        }
        if (engine is PetConversationLifecycle) {
          (engine as PetConversationLifecycle).speechCompleted(
            parsed['status'] == 'completed',
          );
        }
        onActivity?.call('idle');
        return;
      }
      final delivery = _speech;
      if (delivery == null ||
          parsed['id'] is! String ||
          parsed['status'] is! String) {
        _fail(WebSocketStatus.unsupportedData);
        return;
      }
      try {
        delivery.done(parsed['id'] as String, parsed['status'] as String);
      } on StateError {
        _fail(WebSocketStatus.unsupportedData);
        return;
      }
      _speechTimer?.cancel();
      debugPrint(
        'KIWI_TIMING: speech_done_ms=${_responseTiming?.elapsedMilliseconds ?? -1} status=${parsed['status']}',
      );
      _responseTiming = null;
      _speech = null;
      if (engine is PetConversationLifecycle) {
        (engine as PetConversationLifecycle).speechCompleted(
          parsed['status'] == 'completed',
        );
      }
      onActivity?.call('idle');
      return;
    }
    _fail(WebSocketStatus.unsupportedData);
  }

  void _startCapture() {
    if (_processing || !engine.canListen) {
      _pendingRest = false;
      _restTimer?.cancel();
      _restTimer = null;
      _generation++;
      _processing = false;
      _preparedPcm = null;
      _preparedStream = null;
      unawaited(engine.cancelTurn().catchError((Object _) {}));
      _stopping = true;
      _captureStopped = false;
      _send({'type': 'session.end', 'reason': 'unavailable'});
      _armStopTimeout();
      return;
    }
    _generation++;
    final generation = _generation;
    _pendingRest = false;
    _restTimer?.cancel();
    _restTimer = null;
    _capturing = true;
    _captureStopped = false;
    _vadReady = false;
    _turnFrames = 0;
    _speechOnsetLogged = false;
    _responseTiming = null;
    _frames.clear();
    _tokens = 50;
    _lastRefill = _clock.elapsedMilliseconds;
    _captureStartMs = _lastRefill;
    _lastSpeechMs = _lastRefill;
    debugPrint('KIWI_TURN: capture started');
    unawaited(_startVad(generation));
  }

  Future<void> _startVad(int generation, {bool resume = false}) async {
    try {
      await engine.startTurn().timeout(const Duration(seconds: 10));
      if (_closed || generation != _generation || !_capturing) return;
      _vadReady = true;
      debugPrint('KIWI_TURN: vad ready');
      if (!resume) _send({'type': 'stream.ready'});
      onActivity?.call('listening');
      unawaited(_pump(generation));
    } on Object catch (error) {
      debugPrint('KIWI_TURN: vad failed ${error.runtimeType}');
      if (!_closed && generation == _generation) _endCapture('unavailable');
    }
  }

  void _audio(List<int> bytes) {
    final now = _clock.elapsedMilliseconds;
    _tokens = (_tokens + (now - _lastRefill) * .018).clamp(0.0, 50.0);
    _lastRefill = now;
    if (bytes.length != 1920 || _tokens < 1) {
      _fail(WebSocketStatus.policyViolation);
      return;
    }
    _tokens -= 1;
    if (_stopping) return; // already-in-flight audio is deliberately discarded
    if (!_capturing) {
      _fail(WebSocketStatus.unsupportedData);
      return;
    }
    // While a bounded turn is being processed, discard live audio rather
    // than queueing stale speech or terminating an otherwise healthy stream.
    if (_processing) return;
    if (now - _lastSpeechMs >= _idleTimeoutMs) {
      if (engine is PetConversationLifecycle) {
        (engine as PetConversationLifecycle).resetConversation();
      }
      _endCapture('silence');
      return;
    }
    _turnFrames++;
    if (_frames.length >= 16) {
      _endCapture('processing_busy');
      return;
    }
    _frames.add(Uint8List.fromList(bytes));
    unawaited(_pump(_generation));
  }

  Future<void> _pump(int generation) async {
    if (_pumping || !_vadReady || !_capturing) return;
    _pumping = true;
    try {
      while (_frames.isNotEmpty &&
          !_closed &&
          _capturing &&
          generation == _generation) {
        final result = await engine.addFrame(_frames.removeFirst());
        if (_closed || !_capturing || generation != _generation) return;
        if (result.speechDetected) {
          _lastSpeechMs = _clock.elapsedMilliseconds;
          if (!_speechOnsetLogged) {
            _speechOnsetLogged = true;
            debugPrint(
              'KIWI_TIMING: vad_onset_since_capture_ms=${_clock.elapsedMilliseconds - _captureStartMs}',
            );
          }
        }
        final processing = result.processing;
        if (processing != null) {
          debugPrint('KIWI_TURN: speech end after $_turnFrames frames');
          _responseTiming = Stopwatch()..start();
          _processing = true;
          _vadReady = false;
          _frames.clear();
          onActivity?.call('processing');
          unawaited(_waitForTurn(Future.sync(processing), generation));
          return;
        }
      }
    } on Object catch (error) {
      if (!_closed && _capturing && generation == _generation) {
        debugPrint('KIWI_TURN: pump failed ${error.runtimeType}');
        _endCapture('unavailable');
      }
    } finally {
      _pumping = false;
      if (!_closed && _capturing && _vadReady && _frames.isNotEmpty) {
        unawaited(_pump(_generation));
      }
    }
  }

  void _endCapture(String reason, {bool cancelEngine = true}) {
    if (_closed || _stopping) return;
    _capturing = false;
    _vadReady = false;
    _frames.clear();
    _stopping = true;
    _send({'type': 'session.end', 'reason': reason});
    _armStopTimeout();
    if (cancelEngine) {
      _pendingRest = false;
      _generation++;
      unawaited(engine.cancelTurn().catchError((Object _) {}));
    }
  }

  void _armStopTimeout() {
    _stopTimer?.cancel();
    _stopTimer = Timer(
      const Duration(seconds: 10),
      () => _fail(WebSocketStatus.goingAway),
    );
  }

  Future<void> _waitForTurn(
    Future<Uint8List?> processing,
    int generation,
  ) async {
    try {
      final pcm = await processing.timeout(const Duration(seconds: 60));
      debugPrint('KIWI_TURN: turn finished pcm_bytes=${pcm?.length ?? 0}');
      if (_closed || generation != _generation) return;
      if (_pendingRest) {
        _endCapture('rest', cancelEngine: false);
      } else if (pcm != null) {
        _preparedPcm = pcm;
        if (_capturing) _endCapture('speech', cancelEngine: false);
      } else if (engine is PetConversationLifecycle &&
          (engine as PetConversationLifecycle).endCaptureRequested) {
        _endCapture('conversation_end', cancelEngine: false);
      }
    } on Object catch (error) {
      debugPrint('KIWI_TURN: turn failed ${error.runtimeType}');
      if (!_closed && generation == _generation) {
        await engine.cancelTurn().catchError((Object _) {});
        onActivity?.call('turn_error');
      }
    } finally {
      if (!_closed && generation == _generation) {
        _processing = false;
        if (_capturing) {
          _turnFrames = 0;
          _speechOnsetLogged = false;
          _lastSpeechMs = _clock.elapsedMilliseconds;
          unawaited(_startVad(generation, resume: true));
        } else {
          _tryPrepareSpeech();
        }
      }
    }
  }

  void _tryPrepareSpeech() {
    if (_closed ||
        !_captureStopped ||
        _processing ||
        _speech != null ||
        _streamSpeech != null) {
      return;
    }
    if (engine is PetConversationLifecycle &&
        (engine as PetConversationLifecycle).endCaptureRequested) {
      if (!_stopping) _endCapture('conversation_end', cancelEngine: false);
      return;
    }
    if (_pendingRest) {
      if (_pendingIntents.isNotEmpty) {
        _restTimer ??= Timer(const Duration(seconds: 3), () {
          _restTimer = null;
          _pendingRest = false;
          debugPrint(
            'KIWI_TURN: rest cancelled; previous intent not acknowledged',
          );
        });
        return;
      }
      _restTimer?.cancel();
      _restTimer = null;
      _pendingRest = false;
      if (!_caps.contains('rest')) return;
      final random = Random.secure();
      final id = List.generate(
        8,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      if (_pendingIntents.length >= 16) {
        _pendingIntents.remove(_pendingIntents.first);
      }
      _pendingIntents.add(id);
      _send({
        'type': 'pet.intent',
        'version': 2,
        'id': id,
        'ttl_ms': 3000,
        'action': {'name': 'rest'},
      });
      debugPrint('KIWI_TURN: rest intent sent after capture stopped');
      return;
    }
    final source = _preparedStream;
    _preparedStream = null;
    if (source != null) {
      if (!_caps.contains('speech_v1') || !_caps.contains('speech_stream_v1')) {
        if (engine is PetConversationLifecycle) {
          (engine as PetConversationLifecycle).speechCompleted(false);
        }
        onActivity?.call('idle');
        return;
      }
      final random = Random.secure();
      final id = List.generate(
        12,
        (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
      ).join();
      final delivery = SpeechStreamDelivery(id: id);
      delivery.endCapture();
      _streamSpeech = delivery;
      _streamSource = source;
      final ready = Completer<void>();
      _streamReady = ready;
      _send(delivery.captureStopped());
      // Begin validated local synthesis during the handshake, but withhold
      // every PCM frame until speech.ready completes [ready].
      unawaited(_sendStreamAudio(delivery, source, _generation, ready));
      _speechTimer = Timer(const Duration(seconds: 6), () {
        final cancel = delivery.cancel();
        if (cancel != null) _send(cancel);
        _fail(WebSocketStatus.goingAway);
      });
      return;
    }
    final pcm = _preparedPcm;
    _preparedPcm = null;
    if (pcm == null || !_caps.contains('speech_v1')) {
      if (pcm != null && engine is PetConversationLifecycle) {
        (engine as PetConversationLifecycle).speechCompleted(false);
      }
      debugPrint(
        'KIWI_TURN: no speech pcm=${pcm?.length ?? 0} '
        'caps=$_caps',
      );
      onActivity?.call('idle');
      return;
    }
    debugPrint('KIWI_TURN: speech prepared bytes=${pcm.length}');
    final random = Random.secure();
    final id = List.generate(
      12,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    try {
      final delivery = SpeechDelivery(id: id, pcm: pcm);
      delivery.endCapture(); // capture was already stopped by this session
      _speech = delivery;
      _send(delivery.captureStopped());
      _speechTimer = Timer(const Duration(seconds: 6), () {
        final cancel = delivery.cancel();
        if (cancel != null) _send(cancel);
        _fail(WebSocketStatus.goingAway);
      });
    } on Object {
      _fail(WebSocketStatus.unsupportedData);
    }
  }

  Future<void> _sendAudio(SpeechDelivery delivery, int generation) async {
    var firstFrame = true, bytesSent = 0;
    final clock = Stopwatch()..start();
    final pacer = SpeechPacer();
    try {
      while (!_closed &&
          generation == _generation &&
          identical(_speech, delivery) &&
          delivery.phase == SpeechPhase.sending) {
        final frame = delivery.nextFrame();
        if (frame == null) break;
        if (!isAuthorized() || socket.readyState != WebSocket.open) {
          _fail(WebSocketStatus.policyViolation);
          return;
        }
        socket.add(frame);
        if (firstFrame) {
          firstFrame = false;
          debugPrint(
            'KIWI_TIMING: first_pcm_sent_ms=${_responseTiming?.elapsedMilliseconds ?? -1}',
          );
        }
        bytesSent += frame.length;
        final delay = pacer.delayAfterFrameMicros(
          frame.length,
          clock.elapsedMicroseconds,
        );
        await Future<void>.delayed(Duration(microseconds: delay));
      }
      if (_closed ||
          generation != _generation ||
          !identical(_speech, delivery) ||
          delivery.phase != SpeechPhase.sending) {
        return;
      }
      debugPrint(
        'KIWI_TIMING: pcm_send_ms=${clock.elapsedMilliseconds} '
        'pcm_audio_ms=${bytesSent * 1000 ~/ (SpeechDelivery.rate * 2)}',
      );
      _send(delivery.end());
      _speechTimer = Timer(
        const Duration(seconds: 15),
        () => _fail(WebSocketStatus.goingAway),
      );
    } on Object {
      _fail(WebSocketStatus.goingAway);
    }
  }

  Future<void> _sendStreamAudio(
    SpeechStreamDelivery delivery,
    SpeechPcmSource source,
    int generation,
    Completer<void> ready,
  ) async {
    StreamSubscription<Uint8List>? producer;
    final queue = SpeechStreamBuffer();
    final gap = SpeechStreamGapGuard();
    final leadGuard = SpeechStreamLeadGuard();
    final pacer = SpeechPacer();
    final silence = Uint8List(SpeechDelivery.chunkBytes);
    final firstAudioClock = Stopwatch();
    Object? producerError;
    var wakeSignal = Completer<void>();
    void wake() {
      if (!wakeSignal.isCompleted) wakeSignal.complete();
    }

    const initialPrefillFrames = 10; // 200 ms: Kiwi's playback start threshold.
    Stopwatch? clock, paceClock;
    var started = false, totalSilenceMicros = 0, framesSent = 0;
    int? minLeadMicros, maxLeadMicros;
    bool current() =>
        !_closed &&
        generation == _generation &&
        identical(_streamSpeech, delivery) &&
        (delivery.phase == SpeechPhase.waitingForReady ||
            delivery.phase == SpeechPhase.sending);
    bool active() => current() && delivery.phase == SpeechPhase.sending;
    try {
      final stream = source();
      producer = stream.listen(
        (chunk) {
          try {
            if (producerError == null) {
              queue.add(chunk);
              if (!firstAudioClock.isRunning) firstAudioClock.start();
            }
          } on Object catch (error) {
            producerError ??= error;
            unawaited(producer?.cancel().catchError((Object _) {}));
          }
          wake();
        },
        onError: (Object error, StackTrace _) {
          producerError ??= error;
          wake();
        },
        onDone: () {
          queue.finish();
          wake();
        },
        cancelOnError: true,
      );
      _streamSubscription = producer;
      // Synthesis runs while the device releases capture, but nothing is sent
      // before the matching speech.ready arrives.
      while (current() && delivery.phase == SpeechPhase.waitingForReady) {
        if (producerError != null) throw producerError!;
        await ready.future.timeout(
          const Duration(milliseconds: 50),
          onTimeout: () {},
        );
      }
      if (!active()) return;
      while (active()) {
        if (producerError != null) throw producerError!;
        if (!queue.hasAudio && queue.finished) break;
        if (!started &&
            queue.hasAudio &&
            !queue.finished &&
            firstAudioClock.elapsedMilliseconds < streamStartupBufferMillis) {
          // Give subsequent synthesis a bounded head start. The clock begins
          // when PCM arrives, including any overlap with the device handshake.
          // A completed short response never pays the remaining wait.
          final signal = wakeSignal.future;
          wakeSignal = Completer<void>();
          await Future.any([
            signal,
            Future<void>.delayed(const Duration(milliseconds: 20)),
          ]);
          continue;
        }
        if (!queue.finished &&
            !queue.hasFullFrame &&
            (!started ||
                (framesSent < initialPrefillFrames &&
                    clock!.elapsedMilliseconds < 200))) {
          // Do not fill the initial burst with speculative silence. Give a
          // short producer gap time to resolve before starting playback; the
          // deadline still allows a genuinely stalled producer to be bounded.
          final signal = wakeSignal.future;
          wakeSignal = Completer<void>();
          await Future.any([
            signal,
            Future<void>.delayed(const Duration(milliseconds: 20)),
          ]);
          continue;
        }
        if (experimentalLeadWait &&
            !queue.finished &&
            !queue.hasFullFrame &&
            framesSent >= initialPrefillFrames) {
          // The sender deliberately runs ahead of the speaker. Wait while
          // earlier PCM still provides a safety cushion instead of inserting
          // silence immediately at the sender's next pacing deadline.
          final waitMicros = leadGuard.waitMicros(
            samplesSent: delivery.samples,
            elapsedMicros: paceClock!.elapsedMicroseconds,
          );
          if (waitMicros > 0) {
            final signal = wakeSignal.future;
            wakeSignal = Completer<void>();
            await Future.any([
              signal,
              Future<void>.delayed(Duration(microseconds: waitMicros)),
            ]);
            continue;
          }
        }
        final SpeechStreamFrame frame;
        final bool silentOnly;
        if (queue.hasAudio) {
          frame = queue.nextFrame()!;
          silentOnly = frame.paddingBytes == frame.pcm.length;
        } else {
          // At the audio deadline no input is ready. Keep DMA filled rather
          // than pausing the sender until the next synthesis chunk arrives.
          frame = SpeechStreamFrame(silence, silence.length);
          silentOnly = true;
        }
        if (silentOnly) {
          final micros =
              frame.pcm.length * 1000000 ~/ (SpeechDelivery.rate * 2);
          if (!gap.addSilence(micros)) {
            throw TimeoutException('TTS stalled during playback.');
          }
          totalSilenceMicros += micros;
        } else {
          if (started && gap.silenceMicros > 0) {
            debugPrint(
              'KIWI_TIMING: stream_resumed_after_silence_ms=${gap.silenceMicros ~/ 1000}',
            );
          }
          gap.addAudio();
          started = true;
        }
        if (!isAuthorized() || socket.readyState != WebSocket.open) {
          throw StateError('Speech connection unavailable.');
        }
        var preSendWaitMicros = 0;
        if (framesSent >= initialPrefillFrames &&
            streamTargetLeadMillis > 0 &&
            paceClock != null) {
          final frameMicros =
              frame.pcm.length * 1000000 ~/ (SpeechDelivery.rate * 2);
          final leadAfterMicros =
              delivery.samples * 1000000 ~/ SpeechDelivery.rate +
              frameMicros -
              paceClock.elapsedMicroseconds;
          final targetMicros = streamTargetLeadMillis * 1000;
          if (leadAfterMicros > targetMicros) {
            preSendWaitMicros = leadAfterMicros - targetMicros;
          }
        }
        if (preSendWaitMicros > 0) {
          await Future<void>.delayed(Duration(microseconds: preSendWaitMicros));
        }
        if (!active()) return;
        delivery.recordFrame(frame.pcm);
        clock ??= Stopwatch()..start();
        socket.add(frame.pcm);
        if (delivery.samples == frame.pcm.length ~/ 2) {
          debugPrint(
            'KIWI_TIMING: first_pcm_sent_ms=${_responseTiming?.elapsedMilliseconds ?? -1}',
          );
        }
        if (framesSent < initialPrefillFrames) {
          // Fill Kiwi's 200 ms start buffer immediately. Starting playback
          // early leaves a full cushion; subsequent frames stay paced.
          framesSent++;
          if (framesSent == initialPrefillFrames) {
            paceClock = Stopwatch()..start();
            debugPrint(
              'KIWI_TIMING: prefill_sent_ms=${_responseTiming?.elapsedMilliseconds ?? -1}',
            );
          }
          await Future<void>.delayed(Duration.zero);
        } else {
          framesSent++;
          if (started && paceClock != null) {
            final leadMicros =
                delivery.samples * 1000000 ~/ SpeechDelivery.rate -
                paceClock.elapsedMicroseconds;
            minLeadMicros = minLeadMicros == null
                ? leadMicros
                : (leadMicros < minLeadMicros ? leadMicros : minLeadMicros);
            maxLeadMicros = maxLeadMicros == null
                ? leadMicros
                : (leadMicros > maxLeadMicros ? leadMicros : maxLeadMicros);
          }
          if (streamTargetLeadMillis == 0) {
            final delay = pacer.delayAfterFrameMicros(
              frame.pcm.length,
              paceClock!.elapsedMicroseconds,
            );
            await Future<void>.delayed(Duration(microseconds: delay));
          }
        }
      }
      if (!active()) return;
      if (delivery.samples == 0) {
        throw const FormatException('Empty streamed speech.');
      }
      debugPrint(
        'KIWI_TIMING: pcm_send_ms=${clock?.elapsedMilliseconds ?? 0} '
        'pcm_audio_ms=${delivery.samples * 1000 ~/ SpeechDelivery.rate} '
        'inserted_silence_ms=${totalSilenceMicros ~/ 1000} '
        'lead_min_ms=${(minLeadMicros ?? 0) ~/ 1000} '
        'lead_max_ms=${(maxLeadMicros ?? 0) ~/ 1000}',
      );
      _send(delivery.end());
      _speechTimer?.cancel();
      _speechTimer = Timer(
        const Duration(seconds: 15),
        () => _fail(WebSocketStatus.goingAway),
      );
    } on Object catch (error) {
      debugPrint('KIWI_TURN: streamed speech failed ${error.runtimeType}');
      if (current()) {
        final cancel = delivery.cancel();
        if (cancel != null) _send(cancel);
        _fail(WebSocketStatus.goingAway);
      }
    } finally {
      if (identical(_streamSubscription, producer)) _streamSubscription = null;
      if (producer != null) {
        await producer.cancel().catchError((Object _) {});
      }
    }
  }

  void _cleanup() {
    if (engine is PetReactionSink) {
      (engine as PetReactionSink).setReactionSink(null);
    }
    if (engine is PetSpeechHandoffSink) {
      (engine as PetSpeechHandoffSink).setSpeechHandoff(null);
    }
    if (engine is PetStreamingSpeechSink) {
      (engine as PetStreamingSpeechSink).setStreamingSpeechSink(null);
    }
    if (_closed) return;
    _closed = true;
    _generation++;
    if (engine is PetConversationLifecycle) {
      (engine as PetConversationLifecycle).resetConversation();
    }
    _pendingIntents.clear();
    for (final result in _uiIntents.values) {
      if (!result.isCompleted) result.complete('unavailable');
    }
    _uiIntents.clear();
    _pendingRest = false;
    if (engine is PetCapabilitySink) {
      (engine as PetCapabilitySink).setCapabilities(const {});
    }
    _frames.clear();
    _preparedPcm = null;
    _preparedStream = null;
    _streamSource = null;
    _streamSpeech?.cancel();
    _streamSpeech = null;
    _streamReady = null;
    final subscription = _streamSubscription;
    _streamSubscription = null;
    if (subscription != null) {
      unawaited(subscription.cancel().catchError((Object _) {}));
    }
    _helloTimer?.cancel();
    _helloDelay?.cancel();
    _heartbeat?.cancel();
    _stopTimer?.cancel();
    _speechTimer?.cancel();
    _restTimer?.cancel();
    _speech?.cancel();
    _speech = null;
    onPresence(false);
    onActivity?.call('idle');
    unawaited(engine.cancelTurn().catchError((Object _) {}));
    unawaited(_subscription?.cancel());
    if (!_done.isCompleted) _done.complete();
  }

  static bool _keys(Map<String, dynamic> value, Set<String> expected) =>
      value.length == expected.length &&
      value.keys.toSet().containsAll(expected);
}
