import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/local_tts.dart';
import 'package:kiwi_companion/pet_backend/openrouter.dart';
import 'package:kiwi_companion/pet_backend/verified_models.dart';

import 'support/pocket_tts_fake.dart';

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

  test('optional soft limiter raises quiet audio and bounds peaks', () async {
    final speech = await speechDecision();
    final samples = Float32List.fromList([
      0,
      0.1,
      -0.1,
      0.4,
      -0.4,
      1,
      -1,
      0.15,
    ]);
    final tts = LocalTts(
      modelDirectory: '/unused',
      speakerId: 27,
      robotStrength: 0,
      speechGain: 4,
      softLimit: true,
      verifyModels: false,
      runner: (_, _, _, _) async => TtsWaveform(samples, 24000),
    );
    try {
      final pcm = ByteData.sublistView(await tts.synthesize(speech));
      final values = List.generate(
        samples.length,
        (i) => pcm.getInt16(i * 2, Endian.little),
      );
      expect(values[0], 0);
      expect(values[1], closeTo(13107, 4));
      expect(values[2], closeTo(-13107, 4));
      expect(values[3], greaterThan(values[1]));
      expect(values[4], closeTo(-values[3], 2));
      // 0.15 x 4 stays below the compression knee and remains linear.
      expect(values[7], closeTo(19660, 5));
      expect(values.every((value) => value.abs() <= 27852), isTrue);
    } finally {
      tts.close();
    }
  });

  test(
    'pitch processing reserves one bounded event for the filter tail',
    () async {
      final speech = await speechDecision();
      final tts = LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        pitchSemitones: 2,
        verifyModels: false,
        runner: (_, _, _, _) async => TtsWaveform(Float32List(1), 24000),
        streamRunner: (_, _, _, _) => Stream.fromIterable(
          List.generate(LocalTts.maxStreamChunks, (_) => TtsWaveform(Float32List(24), 24000)),
        ),
      );
      try {
        await expectLater(
          tts.synthesizePcmChunks(speech).toList(),
          throwsFormatException,
        );
      } finally {
        tts.close();
      }
    },
  );

  test('pitch processing matches across whole and streaming PCM', () async {
    final speech = await speechDecision();
    final samples = Float32List.fromList(
      List.generate(4000, (i) => (i % 37 - 18) / 100.0),
    );
    final tts = LocalTts(
      modelDirectory: '/unused',
      speakerId: 27,
      robotStrength: 0,
      pitchSemitones: 2,
      verifyModels: false,
      runner: (_, _, _, _) async => TtsWaveform(samples, 24000),
      streamRunner: (_, _, _, _) => Stream.fromIterable([
        TtsWaveform(Float32List.sublistView(samples, 0, 499), 24000),
        TtsWaveform(Float32List.sublistView(samples, 499, 1234), 24000),
        TtsWaveform(Float32List.sublistView(samples, 1234), 24000),
      ]),
    );
    try {
      final whole = await tts.synthesize(speech);
      final chunks = await tts.synthesizePcmChunks(speech).toList();
      expect(chunks.expand((chunk) => chunk).toList(), whole);
      expect(whole.length, lessThan(samples.length * 2));
    } finally {
      tts.close();
    }
  });

  test('zero robot strength preserves the unmodulated waveform', () async {
    final speech = await speechDecision();
    final tts = LocalTts(
      modelDirectory: '/unused',
      speakerId: 27,
      robotStrength: 0,
      verifyModels: false,
      runner: (_, _, _, _) async =>
          TtsWaveform(Float32List.fromList(List.filled(240, 0.25)), 24000),
    );
    try {
      final pcm = ByteData.sublistView(await tts.synthesize(speech));
      expect(pcm.getInt16(218 * 2, Endian.little), closeTo(8192, 2));
    } finally {
      tts.close();
    }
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

  test('streaming splits only a sufficiently long first clause', () {
    expect(
      LocalTts.streamingClauses(
        'That sounds wonderful, tell me more about it.',
      ),
      ['That sounds wonderful,', 'tell me more about it.'],
    );
    expect(LocalTts.streamingClauses('Hello, friend!'), ['Hello, friend!']);
    expect(LocalTts.streamingClauses('A sufficiently long phrase, yes.'), [
      'A sufficiently long phrase, yes.',
    ]);
    expect(LocalTts.streamingClauses('No natural pause here.'), [
      'No natural pause here.',
    ]);
  });

  test(
    'clause synthesis emits first audio before the next clause ends',
    () async {
      final speech = await speechDecision(
        text: 'That sounds wonderful, tell me more about it.',
      );
      final seen = <String>[];
      final second = StreamController<TtsWaveform>();
      final tts = LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        verifyModels: false,
        splitStreamingClauses: true,
        runner: (_, _, _, _) async => TtsWaveform(Float32List(1), 24000),
        streamRunner: (_, text, _, _) {
          seen.add(text);
          return seen.length == 1
              ? Stream.value(TtsWaveform(Float32List.fromList([0.1]), 24000))
              : second.stream;
        },
      );
      final iterator = StreamIterator(tts.synthesizeChunks(speech));
      try {
        expect(await iterator.moveNext(), isTrue);
        expect(iterator.current.samples.single, closeTo(0.1, 0.0001));
        for (var i = 0; i < 10 && seen.length < 2; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        expect(seen, ['That sounds wonderful,', 'tell me more about it.']);
        second.add(TtsWaveform(Float32List.fromList([0.2]), 24000));
        await second.close();
        expect(await iterator.moveNext(), isTrue);
        expect(iterator.current.samples.single, closeTo(0.2, 0.0001));
        expect(await iterator.moveNext(), isFalse);
      } finally {
        await iterator.cancel();
        tts.close();
      }
    },
  );

  test('clause splitting is on by default', () async {
    final speech = await speechDecision(
      text: 'That sounds wonderful, tell me more about it.',
    );
    final seen = <String>[];
    final tts = LocalTts(
      modelDirectory: '/unused',
      speakerId: 27,
      verifyModels: false,
      runner: (_, _, _, _) async => TtsWaveform(Float32List(1), 24000),
      streamRunner: (_, text, _, _) {
        seen.add(text);
        return Stream.value(TtsWaveform(Float32List(1), 24000));
      },
    );
    try {
      await tts.synthesizeChunks(speech).toList();
      expect(seen, ['That sounds wonderful,', 'tell me more about it.']);
    } finally {
      tts.close();
    }
  });

  test('clause splitting can be explicitly disabled', () async {
    final speech = await speechDecision(
      text: 'That sounds wonderful, tell me more about it.',
    );
    final seen = <String>[];
    final tts = LocalTts(
      modelDirectory: '/unused',
      speakerId: 27,
      verifyModels: false,
      splitStreamingClauses: false,
      runner: (_, _, _, _) async => TtsWaveform(Float32List(1), 24000),
      streamRunner: (_, text, _, _) {
        seen.add(text);
        return Stream.value(TtsWaveform(Float32List(1), 24000));
      },
    );
    try {
      await tts.synthesizeChunks(speech).toList();
      expect(seen, ['That sounds wonderful, tell me more about it.']);
    } finally {
      tts.close();
    }
  });

  test('cancelling a clause does not start another native call', () async {
    final speech = await speechDecision(
      text: 'That sounds wonderful, tell me more about it.',
    );
    final seen = <String>[];
    final source = StreamController<TtsWaveform>();
    final first = Completer<void>();
    final tts = LocalTts(
      modelDirectory: '/unused',
      speakerId: 27,
      verifyModels: false,
      splitStreamingClauses: true,
      runner: (_, _, _, _) async => TtsWaveform(Float32List(1), 24000),
      streamRunner: (_, text, _, _) {
        seen.add(text);
        return source.stream;
      },
    );
    final sub = tts.synthesizeChunks(speech).listen((_) => first.complete());
    source.add(TtsWaveform(Float32List(1), 24000));
    await first.future;
    await sub.cancel();
    await source.close();
    for (var i = 0; i < 10 && tts.busy; i++) {
      await Future<void>.delayed(Duration.zero);
    }
    expect(tts.busy, isFalse);
    expect(seen, ['That sounds wonderful,']);
    tts.close();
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

  test('pocket prepare loads once and streams native float chunks without pitch resampling', () async {
    final fake = FakePocketTts();
    final tts = LocalTts(
      modelDirectory: '/unused',
      speakerId: 27,
      verifyModels: false,
      pocketModelDirectory: '/pocket',
      pocketClient: fake,
      pitchSemitones: 2,
      speed: 1.02,
    );
    try {
      await tts.prepare();
      await tts.prepare();
      expect(fake.loadCalls, 1);
      expect(fake.loadedDirectory, '/pocket');
      expect(tts.usesPocket, isTrue);
      final chunks = await tts
          .synthesizePcmTextStream(Future.value('Hello there.'))
          .toList();
      expect(fake.requests.single.text, 'Hello there.');
      expect(chunks.fold<int>(0, (total, chunk) => total + chunk.length), 8);
      expect(tts.busy, isFalse);
    } finally {
      tts.close();
    }
  });

  test(
    'pocket text stream waits for the complete reply then starts once',
    () async {
      final fake = FakePocketTts();
      final chunks = fake.controlled(1);
      final tts = LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        verifyModels: false,
        pocketModelDirectory: '/pocket',
        pocketClient: fake,
        robotStrength: 0,
      );
      final reply = Completer<String>();
      final got = <int>[];
      final done = Completer<void>();
      try {
        await tts.prepare();
        final subscription = tts
            .synthesizePcmTextStream(reply.future)
            .listen(
              (bytes) => got.addAll(bytes),
              onError: done.completeError,
              onDone: done.complete,
            );
        expect(tts.busy, isTrue);
        expect(fake.requests, isEmpty);
        reply.complete('  Complete   reply. ');
        for (var i = 0; i < 50 && fake.requests.isEmpty; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        expect(fake.requests.length, 1);
        expect(fake.requests.single.text, 'Complete   reply.');
        chunks.add(Float32List.fromList([0.25, -0.25]));
        await chunks.close();
        await done.future.timeout(const Duration(seconds: 2));
        expect(got.length, 4);
        expect(tts.busy, isFalse);
        await subscription.cancel();
      } finally {
        tts.close();
      }
    },
  );

  test('pocket cancel reaches the native request and clears busy', () async {
    final fake = FakePocketTts();
    fake.controlled(1);
    final tts = LocalTts(
      modelDirectory: '/unused',
      speakerId: 27,
      verifyModels: false,
      pocketModelDirectory: '/pocket',
      pocketClient: fake,
      robotStrength: 0,
    );
    try {
      await tts.prepare();
      final subscription = tts
          .synthesizePcmTextStream(Future.value('Cancel this reply.'))
          .listen((_) {});
      for (var i = 0; i < 50 && fake.requests.isEmpty; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(fake.requests.length, 1);
      tts.cancel();
      expect(fake.cancelled, contains(fake.requests.single.id));
      for (var i = 0; i < 50 && tts.busy; i++) {
        await Future<void>.delayed(Duration.zero);
      }
      expect(tts.busy, isFalse);
      await subscription.cancel();
    } finally {
      tts.close();
    }
  });

  test(
    'pocket complete fallback keeps natural pitch and rejects bad chunks',
    () async {
      final fake = FakePocketTts();
      final tts = LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        verifyModels: false,
        pocketModelDirectory: '/pocket',
        pocketClient: fake,
        robotStrength: 0,
        pitchSemitones: 2,
      );
      try {
        await tts.prepare();
        final speech = await speechDecision(text: 'Hello there.');
        final pcm = await tts.synthesize(speech);
        expect(fake.requests.single.text, 'Hello there.');
        expect(pcm.length, 8);
        fake.onSynthesize = (_, _, _) =>
            Stream.value(Float32List.fromList([double.nan]));
        await expectLater(
          tts.synthesizePcmTextStream(Future.value('Another reply.')).toList(),
          throwsFormatException,
        );
        expect(tts.busy, isFalse);
      } finally {
        tts.close();
      }
    },
  );

  test(
    'pocket rejects clause-chunk APIs rather than using heuristics',
    () async {
      final fake = FakePocketTts();
      final tts = LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        verifyModels: false,
        pocketModelDirectory: '/pocket',
        pocketClient: fake,
      );
      try {
        await tts.prepare();
        final speech = await speechDecision();
        await expectLater(
          tts.synthesizeChunks(speech).toList(),
          throwsStateError,
        );
      } finally {
        tts.close();
      }
    },
  );
}
