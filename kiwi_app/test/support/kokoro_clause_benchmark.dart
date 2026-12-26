import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show debugPrint;
import 'package:kiwi_companion/pet_backend/local_tts.dart';
import 'package:kiwi_companion/pet_backend/openrouter.dart';

import 'clause_buffer_model.dart';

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

/// Offline, synthetic-only comparison. It does not send or play generated PCM.
/// Each callback is assumed instantly available for playback; requiredStartup
/// is an idealized no-underrun bound, not a simulation of the wire or hardware.
Future<void> benchmarkKokoroClauses(String root) async {
  final phrases = [
    await _decision('That sounds wonderful, tell me more about it.'),
    await _decision(
      'I can help you explore that, and we can take it step by step.',
    ),
  ];
  for (final split in [false, true, true, false]) {
    final tts = LocalTts(
      modelDirectory: root,
      speakerId: 27,
      modelFile: 'model.int8.onnx',
      robotStrength: 10,
      threads: 4,
      splitStreamingClauses: split,
    );
    try {
      await tts.prepare();
      for (var phrase = 0; phrase < phrases.length; phrase++) {
        final clock = Stopwatch()..start();
        final plan = ClauseBufferModel(LocalTts.sampleRate);
        var chunks = 0;
        await for (final wave in tts.synthesizeChunks(phrases[phrase])) {
          final arrival = clock.elapsedMicroseconds;
          plan.add(arrivalMicros: arrival, chunkSamples: wave.samples.length);
          chunks++;
          debugPrint(
            'CLAUSE_BENCH split=$split phrase=$phrase chunk=$chunks '
            'arrival_ms=${arrival ~/ 1000} '
            'audio_ms=${wave.samples.length * 1000 ~/ LocalTts.sampleRate}',
          );
        }
        if (plan.samples == 0 || chunks == 0) {
          throw StateError('Empty benchmark waveform.');
        }
        debugPrint(
          'CLAUSE_BENCH_RESULT split=$split phrase=$phrase '
          'first_ms=${plan.firstArrivalMicros! ~/ 1000} '
          'finish_ms=${clock.elapsedMilliseconds} '
          'audio_ms=${plan.samples * 1000 ~/ LocalTts.sampleRate} '
          'ideal_extra_startup_ms=${(plan.extraStartupMicros + 999) ~/ 1000} '
          'ideal_no_gap_start_ms=${(plan.firstArrivalMicros! + plan.extraStartupMicros + 999) ~/ 1000} '
          'chunks=$chunks',
        );
      }
    } finally {
      tts.close();
      await Future<void>.delayed(const Duration(seconds: 1));
    }
  }
}
