import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:kiwi_companion/pet_backend/local_tts.dart';
import 'package:kiwi_companion/pet_backend/openrouter.dart';

class _Fixture implements DecisionTransport {
  _Fixture(this.text);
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

Future<PetDecision> _decision(String text) async {
  final client = OpenRouterDecisionClient(
    preset: '@preset/test',
    transport: _Fixture(text),
  );
  try {
    return await client.decide(
      apiKey: 'fixture',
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
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const root = String.fromEnvironment('KIWI_TTS_BENCHMARK_ROOT');
  testWidgets(
    'benchmark warmed Kokoro without sound or network',
    (tester) async {
      expect(Platform.isAndroid, isTrue);
      final phrases = [
        await _decision('Hello there, how can I help?'),
        await _decision('It looks lovely today. What have you been up to?'),
      ];
      for (final threads in [4, 2, 4, 2]) {
        final tts = LocalTts(
          modelDirectory: root,
          speakerId: 27,
          modelFile: 'model.int8.onnx',
          robotStrength: 10,
          threads: threads,
        );
        try {
          final load = Stopwatch()..start();
          await tts.prepare();
          debugPrint(
            'TTS_BENCH threads=$threads prime_ms=${load.elapsedMilliseconds}',
          );
          for (var run = 0; run < 2; run++) {
            for (var p = 0; p < phrases.length; p++) {
              final clock = Stopwatch()..start();
              final pcm = await tts.synthesize(phrases[p]);
              clock.stop();
              expect(pcm.length, greaterThan(0));
              debugPrint(
                'TTS_BENCH threads=$threads phrase=$p run=$run '
                'elapsed_ms=${clock.elapsedMilliseconds} audio_ms=${pcm.length * 1000 ~/ 48000}',
              );
            }
          }
        } finally {
          tts.close();
          await Future<void>.delayed(const Duration(seconds: 1));
        }
      }
    },
    skip: root.isEmpty,
    timeout: const Timeout(Duration(minutes: 6)),
  );

  testWidgets(
    'experimental chunk source produces validated native callbacks',
    (tester) async {
      expect(Platform.isAndroid, isTrue);
      final decision = await _decision(
        'It looks lovely today. What have you been up to?',
      );
      final tts = LocalTts(
        modelDirectory: root,
        speakerId: 27,
        modelFile: 'model.int8.onnx',
        robotStrength: 10,
        threads: 4,
      );
      try {
        await tts.prepare();
        final clock = Stopwatch()..start();
        var chunks = 0, total = 0;
        await for (final wave in tts.synthesizeChunks(decision)) {
          chunks++;
          total += wave.samples.length;
          debugPrint(
            'TTS_CHUNKS index=$chunks elapsed_ms=${clock.elapsedMilliseconds} samples=${wave.samples.length}',
          );
        }
        expect(chunks, greaterThan(1));
        expect(total, greaterThan(0));
        expect(total, lessThanOrEqualTo(LocalTts.maxSamples));
        expect(tts.busy, isFalse);
      } finally {
        tts.close();
      }
    },
    skip: root.isEmpty,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
