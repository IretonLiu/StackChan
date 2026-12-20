import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/local_tts.dart';
import 'package:kiwi_companion/pet_backend/openrouter.dart';
import 'package:kiwi_companion/pet_backend/verified_models.dart';

class SpeechFixture implements DecisionTransport {
  SpeechFixture([this.text = 'Hello, friend!']);
  final String text;
  @override
  Future<Uint8List> post(String key, Uint8List body) async =>
      Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'choices': [
              {
                'finish_reason': 'tool_calls',
                'message': {
                  'content': null,
                  'tool_calls': [
                    {
                      'type': 'function',
                      'function': {
                        'name': 'speak_once',
                        'arguments': jsonEncode({'text': text}),
                      },
                    },
                  ],
                },
              },
            ],
          }),
        ),
      );
  @override
  void cancel() {}
  @override
  void close() {}
}

Future<PetDecision> speechDecision({String text = 'Hello, friend!'}) async {
  final client = OpenRouterDecisionClient(
    preset: '@preset/test',
    transport: SpeechFixture(text),
  );
  try {
    return await client.decide(
      apiKey: 'test-key',
      finalTranscript: 'Say hello',
      allowRest: false,
      allowSpeech: true,
      inConversation: false,
    );
  } finally {
    client.close();
  }
}

void main() {
  test('native format is checked before a worker is exposed', () {
    expect(LocalTts.supportsNativeFormat(24000, 28, 27), isTrue);
    expect(LocalTts.supportsNativeFormat(22050, 28, 27), isFalse);
    expect(LocalTts.supportsNativeFormat(0, 28, 27), isFalse);
    expect(LocalTts.supportsNativeFormat(24000, 27, 27), isFalse);
    expect(LocalTts.supportsNativeFormat(24000, 0, 0), isFalse);
    expect(LocalTts.supportsNativeFormat(24000, 28, -1), isFalse);
  });

  test(
    'prepare primes once with a fixed phrase and never returns audio',
    () async {
      final phrases = <String>[];
      final tts = LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        verifyModels: false,
        runner: (_, text, _, _) async {
          phrases.add(text);
          return TtsWaveform(Float32List.fromList([0.1]), 24000);
        },
      );
      try {
        await tts.prepare();
        await tts.prepare();
        expect(phrases, ['Hello.']);
        await tts.synthesize(await speechDecision());
        expect(phrases, ['Hello.', 'Hello, friend!']);
      } finally {
        tts.close();
      }
    },
  );

  test(
    'cancelled prime remains busy and cannot mark the worker ready',
    () async {
      final pendingNative = Completer<TtsWaveform>();
      final tts = LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        verifyModels: false,
        runner: (_, _, _, _) => pendingNative.future,
      );
      final pending = tts.prepare();
      tts.cancel();
      await expectLater(tts.prepare(), throwsStateError);
      pendingNative.complete(TtsWaveform(Float32List.fromList([0.1]), 24000));
      await expectLater(pending, throwsA(isA<TtsCancelled>()));
      tts.close();
    },
  );

  test('prepare rejects invalid priming waveform', () async {
    final tts = LocalTts(
      modelDirectory: '/unused',
      speakerId: 27,
      verifyModels: false,
      runner: (_, _, _, _) async => TtsWaveform(Float32List(0), 24000),
    );
    try {
      await expectLater(tts.prepare(), throwsFormatException);
    } finally {
      tts.close();
    }
  });

  test(
    'converts validated speech to bounded 24 kHz PCM with no boost',
    () async {
      final speech = await speechDecision();
      final tts = LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        robotStrength: 0,
        verifyModels: false,
        runner: (_, _, _, _) async =>
            TtsWaveform(Float32List.fromList([0, 0.5, -0.5, 2]), 24000),
      );
      final bytes = await tts.synthesize(speech);
      final pcm = ByteData.sublistView(bytes);
      expect(bytes.length, 8);
      expect(pcm.getInt16(0, Endian.little), 0);
      expect(pcm.getInt16(2, Endian.little), 16384);
      expect(pcm.getInt16(4, Endian.little), -16384);
      expect(pcm.getInt16(6, Endian.little), 32767);
      tts.close();
    },
  );

  test('optional gain boosts quiet speech but limits peak headroom', () async {
    final speech = await speechDecision();
    for (final entry in [
      (0.25, 16384),
      (0.75, 27852),
      (1.0, 32767),
      (-0.75, -27852),
    ]) {
      final tts = LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        robotStrength: 0,
        speechGain: 2.0,
        verifyModels: false,
        runner: (_, _, _, _) async =>
            TtsWaveform(Float32List.fromList([entry.$1]), 24000),
      );
      try {
        final pcm = ByteData.sublistView(await tts.synthesize(speech));
        expect(pcm.getInt16(0, Endian.little), entry.$2);
      } finally {
        tts.close();
      }
    }
    expect(
      () => LocalTts(modelDirectory: '/unused', speakerId: 27, speechGain: 4.1),
      throwsArgumentError,
    );
  });

  test('lower robot strength retains more of the original waveform', () async {
    final speech = await speechDecision();
    Future<int> sample(int strength) async {
      final tts = LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        robotStrength: strength,
        verifyModels: false,
        runner: (_, _, _, _) async =>
            TtsWaveform(Float32List.fromList(List.filled(240, 0.25)), 24000),
      );
      try {
        final pcm = ByteData.sublistView(await tts.synthesize(speech));
        return pcm.getInt16(218 * 2, Endian.little);
      } finally {
        tts.close();
      }
    }

    final mild = await sample(10);
    final stronger = await sample(25);
    expect(mild, greaterThan(stronger));
    expect(mild, closeTo(6554, 5));
    expect(stronger, closeTo(4096, 5));
  });

  test('experimental chunk source preserves order and bounds', () async {
    final speech = await speechDecision();
    final tts = LocalTts(
      modelDirectory: '/unused',
      speakerId: 27,
      verifyModels: false,
      runner: (_, _, _, _) async => TtsWaveform(Float32List(1), 24000),
      streamRunner: (_, _, _, _) => Stream.fromIterable([
        TtsWaveform(Float32List.fromList([0.1, 0.2]), 24000),
        TtsWaveform(Float32List.fromList([0.3]), 24000),
      ]),
    );
    try {
      final chunks = await tts.synthesizeChunks(speech).toList();
      expect(chunks.map((c) => c.samples.length), [2, 1]);
      expect(chunks.last.samples.single, closeTo(0.3, 0.0001));
      expect(tts.busy, isFalse);
    } finally {
      tts.close();
    }
  });

  test(
    'cancelled chunk stream keeps worker busy until native completion',
    () async {
      final speech = await speechDecision();
      final source = StreamController<TtsWaveform>();
      final first = Completer<void>();
      final tts = LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        verifyModels: false,
        runner: (_, _, _, _) async => TtsWaveform(Float32List(1), 24000),
        streamRunner: (_, _, _, _) => source.stream,
      );
      final subscription = tts
          .synthesizeChunks(speech)
          .listen((_) => first.complete());
      source.add(TtsWaveform(Float32List.fromList([0.1]), 24000));
      await first.future;
      await subscription.cancel();
      expect(tts.busy, isTrue);
      await expectLater(
        tts.synthesizeChunks(speech).toList(),
        throwsStateError,
      );
      source.add(TtsWaveform(Float32List.fromList([0.2]), 24000));
      await source.close();
      for (var i = 0; i < 10 && tts.busy; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(tts.busy, isFalse);
      tts.close();
    },
  );

  test(
    'experimental chunk source rejects invalid or excessive output',
    () async {
      final speech = await speechDecision();
      for (final wave in [
        TtsWaveform(Float32List(0), 24000),
        TtsWaveform(Float32List(1), 22050),
        TtsWaveform(Float32List(LocalTts.maxSamples + 1), 24000),
        TtsWaveform(Float32List.fromList([double.nan]), 24000),
      ]) {
        final tts = LocalTts(
          modelDirectory: '/unused',
          speakerId: 27,
          verifyModels: false,
          runner: (_, _, _, _) async => TtsWaveform(Float32List(1), 24000),
          streamRunner: (_, _, _, _) => Stream.value(wave),
        );
        try {
          await expectLater(
            tts.synthesizeChunks(speech).toList(),
            throwsFormatException,
          );
        } finally {
          tts.close();
        }
      }
    },
  );

  test(
    'stream has an absolute deadline even when chunks keep arriving',
    () async {
      final speech = await speechDecision();
      final tts = LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        verifyModels: false,
        streamDeadline: const Duration(milliseconds: 80),
        runner: (_, _, _, _) async => TtsWaveform(Float32List(1), 24000),
        streamRunner: (_, _, _, _) => Stream.periodic(
          const Duration(milliseconds: 10),
          (_) => TtsWaveform(Float32List(1), 24000),
        ).take(50),
      );
      try {
        await expectLater(
          tts.synthesizeChunks(speech).toList(),
          throwsA(isA<TimeoutException>()),
        );
        expect(tts.busy, isFalse);
      } finally {
        tts.close();
      }
    },
  );

  test(
    'stream rejects excess chunk events even if sample total is small',
    () async {
      final speech = await speechDecision();
      final tts = LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        verifyModels: false,
        runner: (_, _, _, _) async => TtsWaveform(Float32List(1), 24000),
        streamRunner: (_, _, _, _) => Stream.fromIterable(
          List.generate(
            LocalTts.maxStreamChunks + 1,
            (_) => TtsWaveform(Float32List(1), 24000),
          ),
        ),
      );
      try {
        await expectLater(
          tts.synthesizeChunks(speech).toList(),
          throwsFormatException,
        );
      } finally {
        tts.close();
      }
    },
  );

  test('stream PCM preserves modulation phase across native chunks', () async {
    final speech = await speechDecision();
    final samples = Float32List.fromList(List.filled(600, 0.2));
    final tts = LocalTts(
      modelDirectory: '/unused',
      speakerId: 27,
      verifyModels: false,
      robotStrength: 10,
      speechGain: 1,
      runner: (_, _, _, _) async => TtsWaveform(samples, 24000),
      streamRunner: (_, _, _, _) => Stream.fromIterable([
        TtsWaveform(Float32List.fromList(samples.sublist(0, 271)), 24000),
        TtsWaveform(Float32List.fromList(samples.sublist(271)), 24000),
      ]),
    );
    try {
      final whole = await tts.synthesize(speech);
      final chunks = await tts.synthesizePcmChunks(speech).toList();
      expect(chunks.expand((c) => c).toList(), whole);
    } finally {
      tts.close();
    }
  });

  test('higher opt-in gain is still limited by waveform peaks', () async {
    final speech = await speechDecision();
    final tts = LocalTts(
      modelDirectory: '/unused',
      speakerId: 27,
      robotStrength: 0,
      speechGain: 3.6,
      verifyModels: false,
      runner: (_, _, _, _) async =>
          TtsWaveform(Float32List.fromList([0.1, -0.5]), 24000),
    );
    try {
      final pcm = ByteData.sublistView(await tts.synthesize(speech));
      expect(pcm.getInt16(2, Endian.little), -27852);
      expect(pcm.getInt16(0, Endian.little), lessThan(10000));
    } finally {
      tts.close();
    }
  });

  test(
    'rejects wrong sample rate, oversized audio and nonfinite output',
    () async {
      final speech = await speechDecision();
      for (final wave in [
        TtsWaveform(Float32List(0), 24000),
        TtsWaveform(Float32List(10), 22050),
        TtsWaveform(Float32List(LocalTts.maxSamples + 1), 24000),
        TtsWaveform(Float32List.fromList([double.nan]), 24000),
      ]) {
        final tts = LocalTts(
          modelDirectory: '/unused',
          speakerId: 27,
          verifyModels: false,
          runner: (_, _, _, _) async => wave,
        );
        await expectLater(tts.synthesize(speech), throwsFormatException);
        tts.close();
      }
    },
  );

  test(
    'cancelled native generation remains busy and never returns late audio',
    () async {
      final speech = await speechDecision();
      final pendingNative = Completer<TtsWaveform>();
      final tts = LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        verifyModels: false,
        runner: (_, _, _, _) => pendingNative.future,
      );
      final pending = tts.synthesize(speech);
      tts.cancel();
      await expectLater(tts.synthesize(speech), throwsStateError);
      pendingNative.complete(TtsWaveform(Float32List.fromList([0.1]), 24000));
      await expectLater(pending, throwsA(isA<TtsCancelled>()));
      tts.close();
    },
  );

  test('fails closed when TTS model files are missing', () async {
    final dir = await Directory.systemTemp.createTemp('kiwi-tts-test-');
    try {
      final tts = LocalTts(modelDirectory: dir.path, speakerId: 27);
      await expectLater(
        tts.synthesize(await speechDecision()),
        throwsFormatException,
      );
      tts.close();
    } finally {
      await dir.delete();
    }
  });

  test(
    'real native worker validates format and emits bounded sentence chunks',
    () async {
      final model = Platform.environment['KIWI_TEST_TTS_INT8_MODEL']!;
      final tts = LocalTts(
        modelDirectory: model,
        speakerId: 27,
        modelFile: 'model.int8.onnx',
        threads: 2,
      );
      try {
        await tts.prepare();
        final speech = await speechDecision(
          text: 'Hello there. What can I do for you?',
        );
        final chunks = await tts.synthesizeChunks(speech).toList();
        // The runtime may batch the entire utterance into one callback.
        expect(chunks.length, greaterThan(0));
        expect(
          chunks.every((c) => c.sampleRate == 24000 && c.samples.isNotEmpty),
          isTrue,
        );
        expect(
          chunks.fold<int>(0, (n, c) => n + c.samples.length),
          lessThanOrEqualTo(LocalTts.maxSamples),
        );
        expect(tts.busy, isFalse);
      } finally {
        tts.close();
      }
    },
    skip: Platform.environment['KIWI_TEST_TTS_INT8_MODEL'] == null,
  );

  test('loaded Kokoro worker survives removed model files; new worker rejects them', () async {
    final source = Directory(Platform.environment['KIWI_TEST_TTS_INT8_MODEL']!);
    final temp = await Directory.systemTemp.createTemp('kiwi-tts-loaded-');
    for (final name in kokoroInt8ModelHashes.keys) {
      await File('${source.path}/$name').copy('${temp.path}/$name');
    }
    final loaded = LocalTts(
      modelDirectory: temp.path,
      speakerId: 27,
      modelFile: 'model.int8.onnx',
    );
    final fresh = LocalTts(
      modelDirectory: temp.path,
      speakerId: 27,
      modelFile: 'model.int8.onnx',
    );
    try {
      await loaded.prepare();
      for (final name in kokoroInt8ModelHashes.keys) {
        await File('${temp.path}/$name').delete();
      }
      final pcm = await loaded.synthesize(await speechDecision());
      expect(pcm.length, greaterThan(4800));
      await expectLater(fresh.prepare(), throwsFormatException);
    } finally {
      loaded.close();
      fresh.close();
      await temp.delete(recursive: true);
    }
  }, skip: Platform.environment['KIWI_TEST_TTS_INT8_MODEL'] == null);

  test('synthesizes the explicitly staged public Kokoro fixture', () async {
    final model = Platform.environment['KIWI_TEST_TTS_MODEL']!;
    final tts = LocalTts(modelDirectory: model, speakerId: 27);
    final pcm = await tts.synthesize(await speechDecision());
    expect(pcm.length, greaterThan(4800));
    expect(pcm.length, lessThanOrEqualTo(LocalTts.maxSamples * 2));
    tts.close();
  }, skip: Platform.environment['KIWI_TEST_TTS_MODEL'] == null);
}
