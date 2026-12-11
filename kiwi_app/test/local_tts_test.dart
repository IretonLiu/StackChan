import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/local_tts.dart';
import 'package:kiwi_companion/pet_backend/openrouter.dart';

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

  test('synthesizes the explicitly staged public Kokoro fixture', () async {
    final model = Platform.environment['KIWI_TEST_TTS_MODEL']!;
    final tts = LocalTts(modelDirectory: model, speakerId: 27);
    final pcm = await tts.synthesize(await speechDecision());
    expect(pcm.length, greaterThan(4800));
    expect(pcm.length, lessThanOrEqualTo(LocalTts.maxSamples * 2));
    tts.close();
  }, skip: Platform.environment['KIWI_TEST_TTS_MODEL'] == null);
}
