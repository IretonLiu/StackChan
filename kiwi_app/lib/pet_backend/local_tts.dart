import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'openrouter.dart';
import 'verified_models.dart';

class TtsCancelled implements Exception {
  const TtsCancelled();
}

class TtsWaveform {
  const TtsWaveform(this.samples, this.sampleRate);
  final Float32List samples;
  final int sampleRate;
}

/// Local Kokoro prototype. It accepts only a speech decision produced by the
/// strict validator. No synthesis result is sent to a device by this class.
/// A cancelled native call continues off-UI until it returns; admission remains
/// busy and the late result is discarded.
class LocalTts {
  LocalTts({
    required this.modelDirectory,
    required this.speakerId,
    this.threads = 2,
    this.robotStrength = 25,
    this.speechGain = 1.0,
    this.streamDeadline = const Duration(seconds: 30),
    this.verifyModels = true,
    this.modelFile = 'model.onnx',
    Future<TtsWaveform> Function(String, String, int, int)? runner,
    Stream<TtsWaveform> Function(String, String, int, int)? streamRunner,
  }) : _injectedRunner = runner,
       _injectedStreamRunner = streamRunner {
    if (modelDirectory.isEmpty ||
        modelDirectory.length > 4096 ||
        speakerId < 0 ||
        speakerId > 1000 ||
        threads < 1 ||
        threads > 4 ||
        robotStrength < 0 ||
        robotStrength > 100 ||
        !speechGain.isFinite ||
        speechGain < 1.0 ||
        speechGain > 4.0 ||
        streamDeadline <= Duration.zero ||
        streamDeadline > const Duration(seconds: 60) ||
        !{'model.onnx', 'model.int8.onnx'}.contains(modelFile) ||
        (!verifyModels && runner == null)) {
      throw ArgumentError('Invalid TTS configuration.');
    }
  }
  static const sampleRate = 24000;
  static const maxSamples = sampleRate * 12;
  // Native callbacks are sentence-sized; cap event count as well as samples
  // so a stalled subscriber cannot accumulate a huge number of tiny objects.
  static const maxStreamChunks = 32;

  /// Check native metadata before any callback is accepted or exposed.
  static bool supportsNativeFormat(
    int actualSampleRate,
    int speakers,
    int speaker,
  ) =>
      actualSampleRate == sampleRate &&
      speakers > 0 &&
      speaker >= 0 &&
      speaker < speakers;

  final String modelDirectory;
  final int speakerId, threads, robotStrength;
  final double speechGain;
  final Duration streamDeadline;

  /// Tests that inject a runner disable the on-disk manifest check.
  final bool verifyModels;
  final String modelFile;
  final Future<TtsWaveform> Function(String, String, int, int)? _injectedRunner;
  final Stream<TtsWaveform> Function(String, String, int, int)?
  _injectedStreamRunner;
  int _generation = 0;
  bool _busy = false, _closed = false, _workerStartFailed = false;
  bool _primed = false;
  bool get busy => _busy;
  bool get workerStartFailed => _workerStartFailed;

  /// Verify, load, and prime the persistent native engine before capture.
  /// The fixed test phrase and waveform never leave this process or get played.
  /// An existing worker is primed only once and reuses its loaded model.
  Future<void> prepare() async {
    if (_closed || _busy || _workerStartFailed) {
      throw StateError('TTS is unavailable or busy.');
    }
    if (_primed) return;
    final generation = _generation;
    _busy = true;
    final timer = Stopwatch()..start();
    try {
      final runner = _injectedRunner;
      final TtsWaveform wave;
      if (runner != null) {
        wave = await runner(modelDirectory, 'Hello.', speakerId, threads);
      } else {
        final worker = await _ensureWorker(
          modelDirectory,
          speakerId,
          threads,
          modelFile,
          generation,
        );
        try {
          wave = await worker
              .synthesize('Hello.')
              .timeout(const Duration(seconds: 60));
        } on Object {
          // A timed-out native call may still be running; do not admit another.
          _workerStartFailed = true;
          rethrow;
        }
      }
      if (_closed || generation != _generation) throw const TtsCancelled();
      if (wave.sampleRate != sampleRate ||
          wave.samples.isEmpty ||
          wave.samples.length > maxSamples ||
          wave.samples.any((sample) => !sample.isFinite)) {
        throw const FormatException('Invalid TTS warm-up waveform.');
      }
      _primed = true;
      debugPrint(
        'KIWI_TIMING: tts_prepare_and_prime_ms=${timer.elapsedMilliseconds}',
      );
    } finally {
      _busy = false;
    }
  }

  Future<Uint8List> synthesize(PetDecision decision) async {
    if (_closed || _busy || _workerStartFailed) {
      throw StateError('TTS is unavailable or busy.');
    }
    if (!{
          'speak_once',
          'start_conversation',
          'speak_reply',
        }.contains(decision.name) ||
        decision.text == null) {
      throw ArgumentError('A validated speech decision is required.');
    }
    final generation = _generation;
    _busy = true;
    try {
      if (_closed || generation != _generation) throw const TtsCancelled();
      final runner = _injectedRunner;
      final wave = runner == null
          ? await _generateIsolated(
              modelDirectory,
              decision.text!,
              speakerId,
              threads,
              modelFile,
              generation,
            )
          : await runner(modelDirectory, decision.text!, speakerId, threads);
      if (_closed || generation != _generation) throw const TtsCancelled();
      if (wave.sampleRate != sampleRate ||
          wave.samples.isEmpty ||
          wave.samples.length > maxSamples) {
        throw const FormatException('Invalid bounded TTS waveform.');
      }
      return _encodePcm(wave.samples, sampleOffset: 0);
    } finally {
      _busy = false;
    }
  }

  /// Encode a bounded native chunk while preserving modulation phase. For
  /// streaming, the peak limiter operates per chunk because future peaks are
  /// unknown; this may produce different loudness from full-utterance PCM.
  Uint8List _encodePcm(Float32List samples, {required int sampleOffset}) {
    final pcm = ByteData(samples.length * 2);
    final amount = robotStrength / 100.0;
    var peak = 0, clipped = 0;
    for (var i = 0; i < samples.length; i++) {
      final sample = samples[i];
      if (!sample.isFinite) {
        throw const FormatException('Invalid TTS sample.');
      }
      final modulation =
          (1 - amount) +
          amount * math.cos((i + sampleOffset) * 2 * math.pi * 55 / sampleRate);
      // No automatic loudness boost: saturate only to protect PCM conversion.
      final raw = (sample * modulation * 32767).round();
      if (raw < -32768 || raw > 32767) clipped++;
      final value = raw.clamp(-32768, 32767);
      final magnitude = value.abs();
      if (magnitude > peak) peak = magnitude;
      pcm.setInt16(i * 2, value, Endian.little);
    }
    // Increase quiet test speech conservatively while keeping at least 15%
    // digital peak headroom. Never attenuate a naturally hot waveform.
    // This is not an acoustic volume limiter; firmware gain must not stack.
    final gain = peak == 0
        ? 1.0
        : math.min(speechGain, math.max(1.0, 27852.0 / peak));
    var sumSquares = 0.0, outputPeak = 0;
    for (var i = 0; i < samples.length; i++) {
      final value = (pcm.getInt16(i * 2, Endian.little) * gain).round();
      pcm.setInt16(i * 2, value, Endian.little);
      final magnitude = value.abs();
      if (magnitude > outputPeak) outputPeak = magnitude;
      sumSquares += value * value;
    }
    // Aggregate output levels only: no speech samples or text are retained.
    debugPrint(
      'KIWI_TTS_LEVEL: rms=${math.sqrt(sumSquares / samples.length).round()} '
      'peak=$outputPeak clipped_samples=$clipped samples=${samples.length} '
      'gain=${gain.toStringAsFixed(2)}',
    );
    return pcm.buffer.asUint8List();
  }

  /// Raw sentence-chunk source used by the negotiated streaming session.
  /// Does not play audio or apply gain/modulation; [synthesizePcmChunks] does
  /// the PCM conversion. At most [maxSamples] are emitted. Cancellation
  /// discards late chunks but keeps the engine busy until native completion.
  Stream<TtsWaveform> synthesizeChunks(PetDecision decision) {
    if (_closed || _busy || _workerStartFailed) {
      return Stream.error(StateError('TTS is unavailable or busy.'));
    }
    if (!{
          'speak_once',
          'start_conversation',
          'speak_reply',
        }.contains(decision.name) ||
        decision.text == null) {
      return Stream.error(
        ArgumentError('A validated speech decision is required.'),
      );
    }
    final generation = _generation;
    final controller = StreamController<TtsWaveform>();
    var finished = false;
    controller.onCancel = () {
      if (!finished && generation == _generation) cancel();
    };
    _busy = true;
    Future<void> run() async {
      final clock = Stopwatch()..start();
      StreamIterator<TtsWaveform>? iterator;
      Duration remaining() {
        final value = streamDeadline - clock.elapsed;
        if (value <= Duration.zero) {
          throw TimeoutException('TTS stream deadline exceeded.');
        }
        return value;
      }

      try {
        final injected = _injectedStreamRunner;
        final Stream<TtsWaveform> source;
        if (injected != null) {
          source = injected(modelDirectory, decision.text!, speakerId, threads);
        } else {
          final worker = await _ensureWorker(
            modelDirectory,
            speakerId,
            threads,
            modelFile,
            generation,
          ).timeout(remaining());
          source = worker.synthesizeChunks(decision.text!);
        }
        var total = 0, chunks = 0;
        iterator = StreamIterator(source);
        while (await iterator.moveNext().timeout(remaining())) {
          final chunk = iterator.current;
          total += chunk.samples.length;
          if (++chunks > maxStreamChunks ||
              chunk.sampleRate != sampleRate ||
              chunk.samples.isEmpty ||
              total > maxSamples ||
              chunk.samples.any((sample) => !sample.isFinite)) {
            throw const FormatException('Invalid bounded TTS chunk.');
          }
          if (!_closed && generation == _generation && !controller.isClosed) {
            controller.add(chunk);
          }
        }
        if (total == 0) throw const FormatException('Empty TTS stream.');
      } on Object catch (error, stack) {
        if (!_closed && generation == _generation && !controller.isClosed) {
          controller.addError(error, stack);
        }
        // Native work may survive a timeout or validation failure. Invalidate
        // delayed startup and never admit another job into this worker.
        if (_injectedStreamRunner == null && !_closed) {
          _workerStartFailed = true;
          if (generation == _generation) cancel();
        }
      } finally {
        if (iterator != null) {
          unawaited(iterator.cancel().catchError((Object _) {}));
        }
        _busy = false;
        finished = true;
        unawaited(controller.close());
      }
    }

    unawaited(run());
    return controller.stream;
  }

  /// Convert streamed callbacks to PCM without playing them. The caller must
  /// reframe across callback boundaries and enforce the device handshake.
  Stream<Uint8List> synthesizePcmChunks(PetDecision decision) async* {
    var offset = 0;
    await for (final wave in synthesizeChunks(decision)) {
      yield _encodePcm(wave.samples, sampleOffset: offset);
      offset += wave.samples.length;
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

  _TtsWorker? _worker;

  /// Keep the verified engine alive between replies.
  Future<TtsWaveform> _generateIsolated(
    String directory,
    String text,
    int speaker,
    int threads,
    String modelFile,
    int generation,
  ) async {
    final worker = await _ensureWorker(
      directory,
      speaker,
      threads,
      modelFile,
      generation,
    );
    return worker.synthesize(text);
  }

  Future<_TtsWorker> _ensureWorker(
    String directory,
    int speaker,
    int threads,
    String modelFile,
    int generation,
  ) async {
    var worker = _worker;
    if (worker == null) {
      if (verifyModels) {
        await verifyModelFiles(
          directory,
          modelFile == 'model.onnx' ? kokoroModelHashes : kokoroInt8ModelHashes,
        );
      }
      if (_closed || generation != _generation) throw const TtsCancelled();
      try {
        worker = await _TtsWorker.start(directory, speaker, threads, modelFile);
      } on Object {
        // Native initialization can outlive its timeout. Do not start another
        // worker until the app process is restarted and resources are reviewed.
        _workerStartFailed = true;
        rethrow;
      }
      if (_closed || generation != _generation) {
        worker.close();
        throw const TtsCancelled();
      }
      _worker = worker;
    }
    return worker;
  }
}

/// A long-lived Kokoro engine in its own isolate, so UI and socket work are
/// never blocked by native inference.
class _TtsWorker {
  _TtsWorker(this._commands);
  final SendPort _commands;
  Future<TtsWaveform> synthesize(String text) {
    final reply = ReceivePort();
    _commands.send([reply.sendPort, text]);
    return reply.first
        .then((dynamic message) {
          if (message is! TransferableTypedData) {
            throw const FormatException('TTS engine failed.');
          }
          return TtsWaveform(
            message.materialize().asFloat32List(),
            LocalTts.sampleRate,
          );
        })
        .whenComplete(reply.close);
  }

  Stream<TtsWaveform> synthesizeChunks(String text) async* {
    final reply = ReceivePort();
    _commands.send([reply.sendPort, text, 'chunks']);
    try {
      await for (final dynamic message in reply) {
        if (message == 'done') return;
        if (message is! TransferableTypedData) {
          throw const FormatException('TTS streaming engine failed.');
        }
        yield TtsWaveform(
          message.materialize().asFloat32List(),
          LocalTts.sampleRate,
        );
      }
    } finally {
      reply.close();
    }
  }

  void close() => _commands.send('close');

  static Future<_TtsWorker> start(
    String directory,
    int speaker,
    int threads,
    String modelFile,
  ) async {
    final ready = ReceivePort();
    final isolate = await Isolate.spawn(
      _workerMain,
      [ready.sendPort, directory, speaker, threads, modelFile],
      onExit: ready.sendPort,
      onError: ready.sendPort,
    );
    var started = false;
    try {
      final message = await ready.first.timeout(const Duration(seconds: 60));
      if (message is! SendPort) {
        throw const FormatException('TTS engine failed to start.');
      }
      started = true;
      return _TtsWorker(message);
    } finally {
      if (!started) isolate.kill(priority: Isolate.immediate);
      ready.close();
    }
  }
}

void _workerMain(List<Object> args) {
  final output = args[0] as SendPort;
  final directory = args[1] as String;
  final speaker = args[2] as int;
  final threads = args[3] as int;
  final modelFile = args[4] as String;
  sherpa.initBindings();
  final engine = _openEngine(directory, threads, modelFile);
  // Validate native format before signalling readiness or emitting chunks.
  if (!LocalTts.supportsNativeFormat(
    engine.sampleRate,
    engine.numSpeakers,
    speaker,
  )) {
    engine.free();
    output.send(null);
    return;
  }
  final commands = ReceivePort();
  output.send(commands.sendPort);
  commands.listen((dynamic message) {
    if (message == 'close') {
      engine.free();
      commands.close();
      return;
    }
    if (message is! List || (message.length != 2 && message.length != 3)) {
      return;
    }
    final reply = message[0] as SendPort;
    try {
      if (message.length == 3 && message[2] == 'chunks') {
        _generateChunks(engine, message[1] as String, speaker, reply);
        reply.send('done');
      } else if (message.length == 2) {
        reply.send(
          TransferableTypedData.fromList([
            _generate(engine, message[1] as String, speaker),
          ]),
        );
      } else {
        reply.send('error');
      }
    } on Object {
      reply.send('error');
    }
  });
}

sherpa.OfflineTts _openEngine(String directory, int threads, String modelFile) {
  final root = Directory(directory).absolute.path;
  String requiredFile(String name) {
    final path = '$root/$name';
    if (FileSystemEntity.typeSync(path) != FileSystemEntityType.file) {
      throw FormatException('TTS model files are unavailable: $name');
    }
    return path;
  }

  final config = sherpa.OfflineTtsConfig(
    model: sherpa.OfflineTtsModelConfig(
      kokoro: sherpa.OfflineTtsKokoroModelConfig(
        model: requiredFile(modelFile),
        voices: requiredFile('voices.bin'),
        tokens: requiredFile('tokens.txt'),
        lexicon: requiredFile('lexicon-gb-en.txt'),
      ),
      numThreads: threads,
      debug: false,
      provider: 'cpu',
    ),
    maxNumSentences: 1,
  );
  return sherpa.OfflineTts(config);
}

void _generateChunks(
  sherpa.OfflineTts engine,
  String text,
  int speaker,
  SendPort reply,
) {
  var seen = 0, chunks = 0;
  var overLimit = false;
  final audio = engine.generateWithCallback(
    text: text,
    sid: speaker,
    speed: 1.0,
    callback: (samples) {
      if (samples.isEmpty) return 1;
      seen += samples.length;
      if (++chunks > LocalTts.maxStreamChunks || seen > LocalTts.maxSamples) {
        overLimit = true;
        return 0;
      }
      reply.send(TransferableTypedData.fromList([samples]));
      return 1;
    },
  );
  if (overLimit ||
      audio.sampleRate != LocalTts.sampleRate ||
      seen == 0 ||
      seen != audio.samples.length) {
    throw const FormatException('TTS exceeded its bounded output.');
  }
}

Float32List _generate(sherpa.OfflineTts engine, String text, int speaker) {
  var seen = 0;
  var overLimit = false;
  final audio = engine.generateWithCallback(
    text: text,
    sid: speaker,
    speed: 1.0,
    callback: (samples) {
      seen += samples.length;
      if (seen > LocalTts.maxSamples) {
        overLimit = true;
        return 0;
      }
      return 1;
    },
  );
  if (overLimit || audio.sampleRate != LocalTts.sampleRate) {
    throw const FormatException('TTS exceeded its bounded output.');
  }
  return audio.samples;
}
