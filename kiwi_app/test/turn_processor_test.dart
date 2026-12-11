import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/local_asr.dart';
import 'package:kiwi_companion/pet_backend/local_tts.dart';
import 'package:kiwi_companion/pet_backend/openrouter.dart';
import 'package:kiwi_companion/pet_backend/turn_processor.dart';

class FakeDecisionTransport implements DecisionTransport {
  FakeDecisionTransport(this.answer);
  final String answer;
  int calls = 0;
  @override
  Future<Uint8List> post(String key, Uint8List body) async {
    calls++;
    return Uint8List.fromList(utf8.encode(answer));
  }

  @override
  void cancel() {}
  @override
  void close() {}
}

String response(String name, Map<String, Object> args) => jsonEncode({
  'choices': [
    {
      'finish_reason': 'tool_calls',
      'message': {
        'content': null,
        'tool_calls': [
          {
            'type': 'function',
            'function': {'name': name, 'arguments': jsonEncode(args)},
          },
        ],
      },
    },
  ],
});

void main() {
  test(
    'complete audio passes through validated decision before synthesis',
    () async {
      final asr = LocalAsr(
        modelDirectory: '/unused',
        verifyModels: false,
        runner: (_, _, _) async => 'Say hello',
      );
      final transport = FakeDecisionTransport(
        response('speak_once', {'text': 'Hello!'}),
      );
      final llm = OpenRouterDecisionClient(
        preset: '@preset/test',
        transport: transport,
      );
      var synthesis = 0;
      final tts = LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        verifyModels: false,
        runner: (_, text, _, _) async {
          synthesis++;
          expect(text, 'Hello!');
          return TtsWaveform(Float32List.fromList([0.1, 0.2]), 24000);
        },
      );
      final processor = PetTurnProcessor(
        asr: asr,
        llm: llm,
        tts: tts,
        readApiKey: () async => 'test-key',
      );
      final result = await processor.process(
        Uint8List(1920),
        allowRest: true,
        allowSpeech: true,
        inConversation: false,
      );
      expect(result!.decision.name, 'speak_once');
      expect(result.speechPcm!.length, 4);
      expect(transport.calls, 1);
      expect(synthesis, 1);
      processor.close();
    },
  );

  test('invalid decision never reaches synthesis', () async {
    final asr = LocalAsr(
      modelDirectory: '/unused',
      verifyModels: false,
      runner: (_, _, _) async => 'hello',
    );
    final llm = OpenRouterDecisionClient(
      preset: '@preset/test',
      transport: FakeDecisionTransport(
        response('speak_reply', {'text': 'not allowed'}),
      ),
    );
    var calls = 0;
    final tts = LocalTts(
      modelDirectory: '/unused',
      speakerId: 27,
      verifyModels: false,
      runner: (_, _, _, _) async {
        calls++;
        return TtsWaveform(Float32List(2), 24000);
      },
    );
    final processor = PetTurnProcessor(
      asr: asr,
      llm: llm,
      tts: tts,
      readApiKey: () async => 'test-key',
    );
    await expectLater(
      processor.process(
        Uint8List(1920),
        allowRest: false,
        allowSpeech: true,
        inConversation: false,
      ),
      throwsFormatException,
    );
    expect(calls, 0);
    processor.close();
  });

  test('cancelling during ASR never sends transcript to provider', () async {
    final delayed = Completer<String>();
    final asr = LocalAsr(
      modelDirectory: '/unused',
      verifyModels: false,
      runner: (_, _, _) => delayed.future,
    );
    final transport = FakeDecisionTransport(
      response('react', {'emotion': 'happy'}),
    );
    final llm = OpenRouterDecisionClient(
      preset: '@preset/test',
      transport: transport,
    );
    final tts = LocalTts(
      modelDirectory: '/unused',
      speakerId: 27,
      verifyModels: false,
      runner: (_, _, _, _) async => TtsWaveform(Float32List(2), 24000),
    );
    final processor = PetTurnProcessor(
      asr: asr,
      llm: llm,
      tts: tts,
      readApiKey: () async => 'test-key',
    );
    final result = processor.process(
      Uint8List(1920),
      allowRest: false,
      allowSpeech: false,
      inConversation: false,
    );
    processor.cancel();
    delayed.complete('hello');
    await expectLater(result, throwsA(isA<TurnCancelled>()));
    expect(transport.calls, 0);
    processor.close();
  });
}
