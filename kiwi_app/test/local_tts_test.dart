import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/local_tts.dart';
import 'package:kiwi_companion/pet_backend/openrouter.dart';
import 'package:kiwi_companion/pet_backend/verified_models.dart';

class SpeechFixture implements DecisionTransport {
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
                        'arguments': jsonEncode({'text': 'Hello, friend!'}),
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

Future<PetDecision> speechDecision() async {
  final client = OpenRouterDecisionClient(
    preset: '@preset/test',
    transport: SpeechFixture(),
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
