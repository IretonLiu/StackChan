import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;
import 'package:kiwi_companion/pet_backend/verified_models.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const root = String.fromEnvironment('KIWI_TTS_BENCHMARK_ROOT');
  testWidgets(
    'measure Kokoro callback timing, synthetic text only',
    (tester) async {
      expect(Platform.isAndroid, isTrue);
      await verifyModelFiles(root, kokoroInt8ModelHashes);
      sherpa.initBindings();
      final engine = sherpa.OfflineTts(
        sherpa.OfflineTtsConfig(
          model: sherpa.OfflineTtsModelConfig(
            kokoro: sherpa.OfflineTtsKokoroModelConfig(
              model: '$root/model.int8.onnx',
              voices: '$root/voices.bin',
              tokens: '$root/tokens.txt',
              lexicon: '$root/lexicon-gb-en.txt',
            ),
            numThreads: 4,
            debug: false,
            provider: 'cpu',
          ),
          maxNumSentences: 1,
        ),
      );
      try {
        engine.generate(text: 'Hello.', sid: 27);
        final texts = [
          'Hello there, how can I help?',
          'It looks lovely today. What have you been up to?',
          'The weather is sunny with scattered clouds, but I cannot see outside.',
        ];
        for (var i = 0; i < texts.length; i++) {
          var calls = 0, total = 0;
          final timer = Stopwatch()..start();
          final audio = engine.generateWithCallback(
            text: texts[i],
            sid: 27,
            callback: (Float32List samples) {
              calls++;
              total += samples.length;
              debugPrint(
                'TTS_CALLBACK text=$i call=$calls elapsed_ms=${timer.elapsedMilliseconds} samples=${samples.length}',
              );
              return 1;
            },
          );
          debugPrint(
            'TTS_CALLBACK text=$i done_ms=${timer.elapsedMilliseconds} calls=$calls callback_samples=$total final_samples=${audio.samples.length}',
          );
          expect(total, audio.samples.length);
          expect(calls, greaterThan(0));
        }
      } finally {
        engine.free();
      }
    },
    skip: root.isEmpty,
    timeout: const Timeout(Duration(minutes: 3)),
  );
}
