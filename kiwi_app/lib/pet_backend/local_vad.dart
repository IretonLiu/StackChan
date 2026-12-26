import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'vad_pcm_buffer.dart';

class VadFrameResult {
  const VadFrameResult({required this.speechDetected, this.completedPcm});
  final bool speechDetected;

  /// A final, bounded segment only; null means no turn is complete.
  final Uint8List? completedPcm;
}

/// One isolate and at most one in-flight frame per wake session. This is a
/// prototype: VAD decisions are not permissions to act and must be followed by
/// final ASR and a validated model call. No microphone or socket is opened.
class LocalVad {
  LocalVad._(this._worker, this._responses, this._exits) {
    _listener = _responses.listen(_onMessage);
    _exitListener = _exits.listen((_) {
      if (!_exited.isCompleted) _exited.complete();
      if (!_closed) _fail(const FormatException('VAD worker exited.'));
    });
  }

  final Isolate _worker;
  final ReceivePort _responses, _exits;
  late final StreamSubscription<dynamic> _listener, _exitListener;
  final Completer<SendPort> _ready = Completer<SendPort>();
  final Completer<void> _exited = Completer<void>();
  Completer<VadFrameResult>? _pending;
  SendPort? _commands;
  bool _closed = false;

  /// Model integrity must be checked before the native runtime loads it.
  static Future<LocalVad> start({
    required String modelPath,
    required String expectedSha256,
  }) async {
    if (!RegExp(r'^[0-9a-f]{64}$').hasMatch(expectedSha256) ||
        await FileSystemEntity.type(modelPath, followLinks: false) !=
            FileSystemEntityType.file) {
      throw const FormatException('VAD model is unavailable or unverified.');
    }
    final file = File(modelPath);
    final length = await file.length();
    if (length <= 0 || length > 20 * 1024 * 1024) {
      throw const FormatException('Invalid VAD model.');
    }
    final actual = (await sha256.bind(file.openRead()).first).toString();
    if (actual != expectedSha256) {
      throw const FormatException('VAD model integrity check failed.');
    }
    final responses = ReceivePort(), exits = ReceivePort();
    final worker = await Isolate.spawn(
      _workerMain,
      [responses.sendPort, modelPath],
      onExit: exits.sendPort,
      onError: exits.sendPort,
    );
    final session = LocalVad._(worker, responses, exits);
    try {
      session._commands = await session._ready.future.timeout(
        const Duration(seconds: 15),
      );
      return session;
    } on Object {
      await session.close();
      rethrow;
    }
  }

  void _onMessage(dynamic message) {
    if (_closed || message is! List || message.isEmpty) return;
    if (message[0] == 'ready' &&
        message.length == 2 &&
        message[1] is SendPort &&
        !_ready.isCompleted) {
      _ready.complete(message[1] as SendPort);
    } else if (message[0] == 'frame' &&
        message.length == 3 &&
        message[1] is bool &&
        _pending != null) {
      final data = message[2];
      if (data != null && data is! TransferableTypedData) {
        _fail(const FormatException('Invalid VAD result.'));
        return;
      }
      final pending = _pending!;
      _pending = null;
      pending.complete(
        VadFrameResult(
          speechDetected: message[1] as bool,
          completedPcm: data == null
              ? null
              : (data as TransferableTypedData).materialize().asUint8List(),
        ),
      );
    } else if (message[0] == 'error') {
      _fail(const FormatException('VAD processing failed.'));
    }
  }

  void _fail(Object error) {
    if (!_ready.isCompleted) _ready.completeError(error);
    final pending = _pending;
    _pending = null;
    if (pending != null && !pending.isCompleted) pending.completeError(error);
    if (!_closed) {
      _closed = true;
      _worker.kill(priority: Isolate.immediate);
      unawaited(_listener.cancel());
      unawaited(_exitListener.cancel());
      _responses.close();
      _exits.close();
    }
  }

  Future<VadFrameResult> addFrame(Uint8List frame) async {
    if (_closed || _commands == null || _pending != null) {
      throw StateError('VAD is closed or busy.');
    }
    if (frame.length != 1920) {
      throw const FormatException('Expected one 60 ms PCM frame.');
    }
    final pending = Completer<VadFrameResult>();
    _pending = pending;
    _commands!.send(
      TransferableTypedData.fromList([Uint8List.fromList(frame)]),
    );
    try {
      return await pending.future.timeout(const Duration(seconds: 3));
    } on TimeoutException {
      _fail(const FormatException('VAD processing timed out.'));
      rethrow;
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    final pending = _pending;
    _pending = null;
    if (pending != null && !pending.isCompleted) {
      pending.completeError(StateError('VAD closed.'));
    }
    if (_commands != null) {
      _commands!.send('close');
      try {
        await _exited.future.timeout(const Duration(seconds: 3));
      } on TimeoutException {
        // A wedged native call may not release its resources promptly; fail
        // closed rather than starting unbounded replacement workers.
        _worker.kill(priority: Isolate.immediate);
      }
    } else {
      _worker.kill(priority: Isolate.immediate);
    }
    await _listener.cancel();
    await _exitListener.cancel();
    _responses.close();
    _exits.close();
  }
}

void _workerMain(List<Object> args) {
  final output = args[0] as SendPort;
  final modelPath = args[1] as String;
  try {
    sherpa.initBindings();
    final vad = sherpa.VoiceActivityDetector(
      config: sherpa.VadModelConfig(
        sileroVad: sherpa.SileroVadModelConfig(
          model: modelPath,
          // Matches the server's proven detector: 0.65 onset, 0.50 offset.
          threshold: 0.65,
          minSpeechDuration: 0.16,
          // Sherpa defaults to 5 s and would split a long sentence.
          maxSpeechDuration: 15.0,
          // Favor faster turn-taking; validate against real conversational pauses.
          minSilenceDuration: 0.35,
          windowSize: 512,
        ),
        sampleRate: 16000,
        numThreads: 1,
        provider: 'cpu',
        debug: false,
      ),
      bufferSizeInSeconds: 16,
    );
    final commands = ReceivePort();
    final window = Float32List(512);
    final audio = VadPcmBuffer();
    var used = 0;
    output.send(['ready', commands.sendPort]);
    commands.listen((dynamic message) {
      if (message == 'close') {
        vad.free();
        commands.close();
        return;
      }
      if (message is! TransferableTypedData) return;
      try {
        final pcm = message.materialize().asUint8List();
        if (pcm.length != 1920) throw const FormatException();
        final data = ByteData.sublistView(pcm);
        var completed = false;
        var detected = false;
        for (var i = 0; i < 960; i++) {
          window[used++] = data.getInt16(i * 2, Endian.little) / 32768.0;
          if (used != 512) continue;
          vad.acceptWaveform(window);
          detected |= vad.isDetected();
          used = 0;
          while (!vad.isEmpty()) {
            if (completed) throw const FormatException();
            final segment = vad.front();
            if (segment.samples.isEmpty) throw const FormatException();
            vad.pop();
            completed = true;
          }
        }
        final turn = audio.add(pcm, detected: detected, completed: completed);
        output.send([
          'frame',
          detected,
          turn == null ? null : TransferableTypedData.fromList([turn]),
        ]);
      } on Object {
        vad.free();
        commands.close();
        output.send(['error']);
      }
    });
  } on Object {
    output.send(['error']);
  }
}
