import 'dart:io';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:kiwi_companion/pet_backend/local_tts.dart';

import '../test/local_tts_test.dart' show speechDecision;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const root = String.fromEnvironment('KIWI_TTS_BENCHMARK_ROOT');
  testWidgets(
    'verified FP16-weight Kokoro runs locally on Android',
    (tester) async {
      expect(Platform.isAndroid, isTrue);
      final tts = LocalTts(
        modelDirectory: root,
        speakerId: 27,
        threads: 4,
        modelFile: 'model.fp16.onnx',
        robotStrength: 0,
        speed: 1.02,
        pitchSemitones: 2,
        splitStreamingClauses: false,
      );
      try {
        await tts.prepare();
        final speech = await speechDecision(
          text: 'Hello there, how can I help?',
        );
        final clock = Stopwatch()..start();
        var count = 0, bytes = 0, first = -1;
        await for (final chunk in tts.synthesizePcmChunks(speech)) {
          first = first < 0 ? clock.elapsedMilliseconds : first;
          count++;
          bytes += chunk.length;
        }
        expect(count, greaterThan(0));
        expect(bytes, greaterThan(0));
        expect(bytes, lessThanOrEqualTo(LocalTts.maxSamples * 2));
        expect(tts.busy, isFalse);
        debugPrint(
          'FP16_PHONE first_ms=$first total_ms=${clock.elapsedMilliseconds} audio_ms=${bytes * 1000 ~/ 48000} chunks=$count',
        );
      } finally {
        tts.close();
      }
    },
    skip: root.isEmpty,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
