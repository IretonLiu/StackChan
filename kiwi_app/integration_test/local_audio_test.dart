import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:kiwi_companion/pet_backend/local_asr.dart';
import 'package:kiwi_companion/pet_backend/local_tts.dart';
import 'package:kiwi_companion/pet_backend/local_vad.dart';
import 'package:kiwi_companion/pet_backend/openrouter.dart';

class _SyntheticDecision implements DecisionTransport {
  @override
  Future<Uint8List> post(String key, Uint8List body) async =>
      Uint8List.fromList(
        utf8.encode(
          jsonEncode({
            'choices': [
              {
                'finish_reason': 'tool_calls',
                'message': {
                  'tool_calls': [
                    {
                      'type': 'function',
                      'function': {
                        'name': 'speak_once',
                        'arguments': '{"text":"Hello, friend!"}',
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

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('Android runs local VAD, ASR and Kokoro on public test data', (
    tester,
  ) async {
    const root = String.fromEnvironment('KIWI_AUDIO_TEST_ROOT');
    if (!Platform.isAndroid || root.isEmpty) {
      throw StateError('Use tools/test_android_audio.sh on an Android phone.');
    }
    final sample = await File('$root/sample.pcm').readAsBytes();
    final vad = await LocalVad.start(
      modelPath: '$root/silero_vad.onnx',
      expectedSha256:
          '9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6',
    );
    var hasSpeech = false, completed = 0;
    try {
      for (var offset = 0; offset < sample.length + 32000; offset += 1920) {
        final frame = Uint8List(1920);
        if (offset < sample.length) {
          final end = offset + 1920 < sample.length
              ? offset + 1920
              : sample.length;
          frame.setRange(0, end - offset, sample.sublist(offset, end));
        }
        final result = await vad.addFrame(frame);
        hasSpeech |= result.speechDetected;
        if (result.completedPcm != null) completed++;
      }
    } finally {
      await vad.close();
    }
    expect(hasSpeech, isTrue);
    expect(completed, greaterThan(0));
    final asr = LocalAsr(modelDirectory: '$root/asr');
    final asrTimer = Stopwatch()..start();
    final asrWarm = Stopwatch();
    try {
      final text = await asr.transcribe(sample);
      asrTimer.stop();
      expect(text.toLowerCase(), contains('nightfall'));
      // Warm turn separates model loading from steady-state recognition.
      asrWarm.start();
      await asr.transcribe(sample);
      asrWarm.stop();
    } finally {
      asr.close();
    }
    asrTimer.stop();
    final llm = OpenRouterDecisionClient(
      preset: '@preset/test',
      transport: _SyntheticDecision(),
    );
    final decision = await llm.decide(
      apiKey: 'synthetic-key',
      finalTranscript: 'Say hello',
      allowRest: false,
      allowSpeech: true,
      inConversation: false,
    );
    llm.close();
    const modelFile = String.fromEnvironment(
      'KIWI_TTS_MODEL_FILE',
      defaultValue: 'model.onnx',
    );
    final tts = LocalTts(
      modelDirectory: '$root/tts',
      speakerId: 27,
      modelFile: modelFile,
    );
    final cold = Stopwatch()..start();
    final warm = Stopwatch();
    try {
      final pcm = await tts.synthesize(decision);
      cold.stop();
      expect(pcm.length, greaterThan(4800));
      expect(pcm.length, lessThanOrEqualTo(LocalTts.maxSamples * 2));
      // Separate one-off model loading from steady-state generation cost.
      warm.start();
      await tts.synthesize(decision);
      warm.stop();
    } finally {
      tts.close();
    }
    // Public sample only. No recognized text or credentials are printed.
    // ignore: avoid_print
    print(
      'LOCAL AUDIO TEST asr_cold_ms=${asrTimer.elapsedMilliseconds} '
      'asr_warm_ms=${asrWarm.elapsedMilliseconds} '
      'tts_cold_ms=${cold.elapsedMilliseconds} '
      'tts_warm_ms=${warm.elapsedMilliseconds} model=$modelFile',
    );
  });
}
