import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'verified_models.dart';

class AsrCancelled implements Exception {
  const AsrCancelled();
}

/// Isolated prototype for the local Zipformer model. Only complete bounded PCM
/// turns are accepted. Native inference runs off the UI isolate; cancellation
/// discards the eventual result but cannot interrupt an in-flight native call.
/// A second inference is refused until the first native job actually finishes.
class LocalAsr {
  LocalAsr({
    required this.modelDirectory,
    this.threads = 2,
    this.verifyModels = true,
    Future<String> Function(String, Uint8List, int)? runner,
  }) : _injectedRunner = runner {
    if (modelDirectory.isEmpty ||
        modelDirectory.length > 4096 ||
        threads < 1 ||
        threads > 4 ||
        (!verifyModels && runner == null)) {
      throw ArgumentError('Invalid ASR configuration.');
    }
  }
  static const maxPcmBytes = 480000;
  final String modelDirectory;
  final int threads;

  /// Tests that inject a runner disable the on-disk manifest check.
  final bool verifyModels;
  final Future<String> Function(String, Uint8List, int)? _injectedRunner;
  _AsrWorker? _worker;
  int _generation = 0;
  bool _busy = false;
  bool _closed = false;
  bool _workerStartFailed = false;
  bool get busy => _busy;
  bool get workerStartFailed => _workerStartFailed;

  /// Preload the recognizer before capture. Each turn still rechecks its
  /// model manifest before using the worker.
  Future<void> prepare() async {
    if (_closed || _busy || _workerStartFailed) {
      throw StateError('ASR is unavailable or busy.');
    }
    if (_worker != null || _injectedRunner != null) return;
    final generation = _generation;
    _busy = true;
    try {
      if (verifyModels) {
        await verifyModelFiles(modelDirectory, zipformerModelHashes);
      }
      if (_closed || generation != _generation) throw const AsrCancelled();
      await _ensureWorker(generation);
    } finally {
      _busy = false;
    }
  }

  Future<_AsrWorker> _ensureWorker(int generation) async {
    var worker = _worker;
    if (worker == null) {
      try {
        worker = await _AsrWorker.start(modelDirectory, threads);
      } on Object {
        _workerStartFailed = true;
        rethrow;
      }
      if (_closed || generation != _generation) {
        worker.close();
        throw const AsrCancelled();
      }
      _worker = worker;
    }
    return worker;
  }

  Future<String> transcribe(Uint8List completePcm) async {
    if (_closed || _busy || _workerStartFailed) {
      throw StateError('ASR is unavailable or busy.');
    }
    if (completePcm.isEmpty ||
        completePcm.length > maxPcmBytes ||
        completePcm.length.isOdd) {
      throw ArgumentError('Expected one bounded 16 kHz mono PCM16 turn.');
    }
    final generation = _generation;
    final pcm = Uint8List.fromList(completePcm);
    final directory = modelDirectory;
    final workerThreads = threads;
    _busy = true;
    try {
      // Verify the files before native loading; no metadata-only cache.
      if (verifyModels) {
        await verifyModelFiles(directory, zipformerModelHashes);
      }
      if (_closed || generation != _generation) throw const AsrCancelled();
      final injected = _injectedRunner;
      final String text;
      if (injected != null) {
        text = await injected(directory, pcm, workerThreads);
      } else {
        final worker = await _ensureWorker(generation);
        text = await worker.transcribe(pcm);
      }
      if (_closed || generation != _generation) throw const AsrCancelled();
      if (text.runes.length > 512) {
        throw const FormatException('ASR transcript exceeds limit.');
      }
      return text;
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
    _worker?.close();
    _worker = null;
  }
}

/// A long-lived recognizer isolate. Building the Zipformer recognizer costs
/// hundreds of milliseconds, so it is created once and reused per turn.
class _AsrWorker {
  _AsrWorker(this._commands);
  final SendPort _commands;

  Future<String> transcribe(Uint8List pcm) {
    final reply = ReceivePort();
    _commands.send([
      reply.sendPort,
      TransferableTypedData.fromList([pcm]),
    ]);
    return reply.first
        .then((dynamic message) {
          if (message is! String) {
            throw const FormatException('ASR engine failed.');
          }
          return message;
        })
        .whenComplete(reply.close);
  }

  void close() => _commands.send('close');

  static Future<_AsrWorker> start(String directory, int threads) async {
    final ready = ReceivePort();
    final isolate = await Isolate.spawn(
      _workerMain,
      [ready.sendPort, directory, threads],
      onExit: ready.sendPort,
      onError: ready.sendPort,
    );
    var started = false;
    try {
      final message = await ready.first.timeout(const Duration(seconds: 60));
      if (message is! SendPort) {
        throw const FormatException('ASR engine failed to start.');
      }
      started = true;
      return _AsrWorker(message);
    } finally {
      if (!started) isolate.kill(priority: Isolate.immediate);
      ready.close();
    }
  }
}

void _workerMain(List<Object> args) {
  final output = args[0] as SendPort;
  final directory = args[1] as String;
  final threads = args[2] as int;
  sherpa.initBindings();
  final recognizer = _openRecognizer(directory, threads);
  final commands = ReceivePort();
  output.send(commands.sendPort);
  commands.listen((dynamic message) {
    if (message == 'close') {
      recognizer.free();
      commands.close();
      return;
    }
    if (message is! List || message.length != 2) return;
    final reply = message[0] as SendPort;
    try {
      final pcm = (message[1] as TransferableTypedData)
          .materialize()
          .asUint8List();
      reply.send(_recognize(recognizer, pcm));
    } on Object {
      reply.send(null);
    }
  });
}

sherpa.OnlineRecognizer _openRecognizer(String directory, int threads) {
  final root = Directory(directory).absolute.path;
  String requiredFile(String name) {
    final path = '$root/$name';
    if (FileSystemEntity.typeSync(path) != FileSystemEntityType.file) {
      throw const FormatException('ASR model files are unavailable.');
    }
    return path;
  }

  final encoder = requiredFile('encoder-epoch-99-avg-1.int8.onnx');
  final decoder = requiredFile('decoder-epoch-99-avg-1.int8.onnx');
  final joiner = requiredFile('joiner-epoch-99-avg-1.int8.onnx');
  final tokens = requiredFile('tokens.txt');
  sherpa.initBindings();
  final model = sherpa.OnlineModelConfig(
    transducer: sherpa.OnlineTransducerModelConfig(
      encoder: encoder,
      decoder: decoder,
      joiner: joiner,
    ),
    tokens: tokens,
    numThreads: threads,
    provider: 'cpu',
    debug: false,
  );
  return sherpa.OnlineRecognizer(sherpa.OnlineRecognizerConfig(model: model));
}

String _recognize(sherpa.OnlineRecognizer recognizer, Uint8List pcm) {
  sherpa.OnlineStream? stream;
  try {
    stream = recognizer.createStream();
    final bytes = ByteData.sublistView(pcm);
    // Provide initial context even when a bounded turn starts mid-utterance.
    // This is generated silence, not an extra microphone recording.
    stream.acceptWaveform(samples: Float32List(8000), sampleRate: 16000);
    // Feed 60 ms at a time and bound decode calls per chunk.
    for (var offset = 0; offset < pcm.length; offset += 1920) {
      final remaining = pcm.length - offset;
      final count = (remaining < 1920 ? remaining : 1920) ~/ 2;
      final samples = Float32List(count);
      for (var i = 0; i < count; i++) {
        samples[i] = bytes.getInt16(offset + i * 2, Endian.little) / 32768.0;
      }
      stream.acceptWaveform(samples: samples, sampleRate: 16000);
      var steps = 0;
      while (recognizer.isReady(stream)) {
        if (++steps > 256) throw StateError('ASR decode bound exceeded.');
        recognizer.decode(stream);
      }
    }
    stream.inputFinished();
    var tailSteps = 0;
    while (recognizer.isReady(stream)) {
      if (++tailSteps > 256) throw StateError('ASR decode bound exceeded.');
      recognizer.decode(stream);
    }
    return recognizer.getResult(stream).text.trim();
  } finally {
    // The recognizer is owned by the worker and reused for the next turn.
    stream?.free();
  }
}
