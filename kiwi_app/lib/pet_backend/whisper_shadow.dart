import 'dart:io';
import 'dart:isolate';

import 'package:flutter/foundation.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'verified_models.dart';

/// Experimental bounded local Whisper worker. The caller controls whether its
/// output is diagnostic or authoritative; only one job may run at a time.
class WhisperShadow {
  WhisperShadow(this.directory, {this.hashesOfFiles});
  final String directory;
  final ModelFileHasher? hashesOfFiles;
  static const hashes = <String, String>{
    'base.en-encoder.int8.onnx':
        'ef6b936f4c9b1d90a3b68634b60c4ed8576b26172b33c2535ec0e933c9edb823',
    'base.en-decoder.int8.onnx':
        'f7162ad6db2dbef16cfaeaa7f945b9d7dd9c1b8d472f6aca82f2273d185e4d41',
    'base.en-tokens.txt':
        '306cd27f03c1a714eca7108e03d66b7dc042abe8c258b44c199a7ed9838dd930',
  };
  SendPort? _commands;
  bool _busy = false, _closed = false, _failed = false, _primed = false;
  int _generation = 0;
  bool get busy => _busy;
  bool get failed => _failed;

  Future<void> _ensureWorker(int generation) async {
    if (_commands != null) return;
    final verification = Stopwatch()..start();
    await verifyModelFiles(directory, hashes, hashesOfFiles: hashesOfFiles);
    debugPrint(
      'KIWI_TIMING: whisper_load_verify_ms=${verification.elapsedMilliseconds}',
    );
    if (_closed || generation != _generation) return;
    final ready = ReceivePort();
    Isolate? isolate;
    try {
      isolate = await Isolate.spawn(
        _worker,
        [ready.sendPort, directory],
        onError: ready.sendPort,
        onExit: ready.sendPort,
      );
      final message = await ready.first.timeout(const Duration(seconds: 60));
      if (message is! SendPort) {
        throw const FormatException('Whisper worker failed.');
      }
      if (_closed || generation != _generation) {
        message.send('close');
        return;
      }
      _commands = message;
    } on Object {
      isolate?.kill(priority: Isolate.immediate);
      _failed = true;
      rethrow;
    } finally {
      ready.close();
    }
  }

  /// Load and exercise inference using synthetic silence before capture.
  /// No microphone input is used and the discarded result is never logged.
  Future<void> prepare() async {
    if (_closed || _busy || _failed) {
      throw StateError('Whisper is unavailable.');
    }
    if (_primed) return;
    final generation = _generation;
    final timer = Stopwatch()..start();
    _busy = true;
    try {
      await _ensureWorker(generation);
      if (_closed || generation != _generation || _commands == null) return;
      await _transcribe(Uint8List(32000));
      if (_closed || generation != _generation) return;
      _primed = true;
      debugPrint(
        'KIWI_TIMING: whisper_prepare_and_prime_ms=${timer.elapsedMilliseconds}',
      );
    } on Object {
      _failed = true;
      rethrow;
    } finally {
      _busy = false;
    }
  }

  Future<String> _transcribe(Uint8List pcm) async {
    final reply = ReceivePort();
    try {
      _commands!.send([
        reply.sendPort,
        TransferableTypedData.fromList([Uint8List.fromList(pcm)]),
      ]);
      final result = await reply.first.timeout(const Duration(seconds: 60));
      if (result is! String || result.runes.length > 512) {
        throw const FormatException('Whisper comparison failed.');
      }
      return result;
    } finally {
      reply.close();
    }
  }

  Future<String?> compare(Uint8List pcm) async {
    if (_closed ||
        _busy ||
        _failed ||
        pcm.isEmpty ||
        pcm.length.isOdd ||
        pcm.length > 480000) {
      return null;
    }
    _busy = true;
    final generation = _generation;
    try {
      // The persistent native worker is verified when it is loaded. A fresh
      // worker always verifies again; existing workers use their loaded model.
      final timer = Stopwatch()..start();
      await _ensureWorker(generation);
      if (_closed || generation != _generation || _commands == null) {
        return null;
      }
      final result = await _transcribe(pcm);
      if (_closed || generation != _generation) return null;
      debugPrint(
        'KIWI_TIMING: whisper_inference_ms=${timer.elapsedMilliseconds}',
      );
      return result;
    } on Object {
      // An in-flight native call may outlive its timeout. Never spawn another.
      _failed = true;
      rethrow;
    } finally {
      _busy = false;
    }
  }

  void cancel() {
    _generation++;
  }

  void close() {
    _closed = true;
    cancel();
    _commands?.send('close');
    _commands = null;
  }
}

void _worker(List<Object> args) {
  final ready = args[0] as SendPort;
  final root = args[1] as String;
  sherpa.initBindings();
  String file(String name) => '${Directory(root).absolute.path}/$name';
  final recognizer = sherpa.OfflineRecognizer(
    sherpa.OfflineRecognizerConfig(
      model: sherpa.OfflineModelConfig(
        whisper: sherpa.OfflineWhisperModelConfig(
          encoder: file('base.en-encoder.int8.onnx'),
          decoder: file('base.en-decoder.int8.onnx'),
          language: 'en',
          task: 'transcribe',
        ),
        tokens: file('base.en-tokens.txt'),
        modelType: 'whisper',
        numThreads: 2,
        debug: false,
      ),
    ),
  );
  final commands = ReceivePort();
  ready.send(commands.sendPort);
  commands.listen((dynamic message) {
    if (message == 'close') {
      recognizer.free();
      commands.close();
      return;
    }
    if (message is! List || message.length != 2) return;
    final reply = message[0] as SendPort;
    sherpa.OfflineStream? stream;
    try {
      final pcm = (message[1] as TransferableTypedData)
          .materialize()
          .asUint8List();
      final bytes = ByteData.sublistView(pcm);
      final samples = Float32List(pcm.length ~/ 2);
      for (var i = 0; i < samples.length; i++) {
        samples[i] = bytes.getInt16(i * 2, Endian.little) / 32768.0;
      }
      stream = recognizer.createStream();
      stream.acceptWaveform(samples: samples, sampleRate: 16000);
      recognizer.decode(stream);
      reply.send(recognizer.getResult(stream).text.trim());
    } on Object {
      reply.send(null);
    } finally {
      stream?.free();
    }
  });
}
