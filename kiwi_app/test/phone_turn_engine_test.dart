import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/local_asr.dart';
import 'package:kiwi_companion/pet_backend/local_tts.dart';
import 'package:kiwi_companion/pet_backend/local_vad.dart';
import 'package:kiwi_companion/pet_backend/openrouter.dart';
import 'package:kiwi_companion/pet_backend/phone_turn_engine.dart';
import 'package:kiwi_companion/pet_backend/turn_engine.dart';

class FakeVad implements LocalVad {
  int frames = 0;
  bool closed = false;
  @override
  Future<VadFrameResult> addFrame(Uint8List frame) async => ++frames == 1
      ? const VadFrameResult(speechDetected: true)
      : VadFrameResult(speechDetected: false, completedPcm: Uint8List(1920));
  @override
  Future<void> close() async {
    closed = true;
  }
}

class FakeTransport implements DecisionTransport {
  FakeTransport(this.response);
  final String response;
  int calls = 0;
  @override
  Future<Uint8List> post(String key, Uint8List body) async {
    calls++;
    return Uint8List.fromList(utf8.encode(response));
  }

  @override
  void cancel() {}
  @override
  void close() {}
}

String response(String tool, Map<String, Object> arguments) => jsonEncode({
  'choices': [
    {
      'finish_reason': 'tool_calls',
      'message': {
        'content': null,
        'tool_calls': [
          {
            'type': 'function',
            'function': {'name': tool, 'arguments': jsonEncode(arguments)},
          },
        ],
      },
    },
  ],
});

class SequenceTransport implements DecisionTransport {
  final List<Map<String, dynamic>> requests = [];
  final List<String> responses;
  SequenceTransport(this.responses);
  @override
  Future<Uint8List> post(String key, Uint8List body) async {
    requests.add(jsonDecode(utf8.decode(body)) as Map<String, dynamic>);
    return Uint8List.fromList(utf8.encode(responses[requests.length - 1]));
  }

  @override
  void cancel() {}
  @override
  void close() {}
}

void main() {
  test('chat trigger matches only the explicit phrase after wake', () {
    expect(isChatTrigger("Let's chat"), isTrue);
    expect(isChatTrigger('Hi Stack Chan, lets chat!'), isTrue);
    expect(isChatTrigger('let us chat'), isTrue);
    expect(isChatTrigger("Stacksham let's chat about something"), isTrue);
    expect(isChatTrigger("Let's chat about tomorrow"), isTrue);
    expect(isChatTrigger("Let's chat. Let's chat."), isTrue);
    expect(isChatTrigger("Let's chat, let's chat, let's chat."), isTrue);
    expect(isChatTrigger('chat'), isTrue);
    expect(isChatTrigger('let chat'), isTrue);
    expect(isChatTrigger('s chat'), isTrue);
    expect(isChatTrigger('hello'), isFalse);
    expect(isChatTrigger('do not say lets chat'), isFalse);
    expect(isChatTrigger("Don't let's chat"), isFalse);
    expect(isChatTrigger('He said "let\'s chat"'), isFalse);
    expect(isChatTrigger("He said 'let's chat'"), isFalse);
    expect(isChatTrigger('if we say lets chat'), isFalse);
    expect(isChatTrigger('lets chat tomorrow'), isFalse);
  });

  test(
    'conversation commits only completed playback and carries bounded history',
    () async {
      final transport = SequenceTransport([
        response('start_conversation', {'text': 'Hello!'}),
        response('start_conversation', {'text': 'Hello again!'}),
        response('speak_reply', {'text': 'Doing well!'}),
        response('end_conversation', {}),
      ]);
      final engine = PhoneTurnEngine(
        openVad: () async => FakeVad(),
        asr: LocalAsr(
          modelDirectory: '/unused',
          verifyModels: false,
          runner: (_, _, _) async => "let's chat",
        ),
        tts: LocalTts(
          modelDirectory: '/unused',
          speakerId: 27,
          verifyModels: false,
          runner: (_, _, _, _) async => TtsWaveform(Float32List(480), 24000),
        ),
        llm: OpenRouterDecisionClient(
          preset: '@preset/test',
          transport: transport,
        ),
        readApiKey: () async => 'key',
      );
      Future<void> turn() async {
        await engine.startTurn();
        await engine.addFrame(Uint8List(1920));
        final frame = await engine.addFrame(Uint8List(1920));
        await frame.processing!();
      }

      try {
        await turn();
        engine.speechCompleted(false);
        await turn();
        expect((transport.requests[1]['messages'] as List).length, 2);
        engine.speechCompleted(true);
        await turn();
        final messages = transport.requests[2]['messages'] as List;
        expect(messages.length, 4);
        expect(messages[1]['content'], "let's chat");
        expect(transport.requests[1]['tool_choice'], 'required');
        expect(messages[2]['content'], 'Hello again!');
        engine.speechCompleted(true);
        await turn();
        expect(engine.endCaptureRequested, isTrue);
        expect((transport.requests[3]['messages'] as List).length, 6);
      } finally {
        await engine.close();
      }
    },
  );

  test('default streaming requires both caps and validated decision', () async {
    var wholeCalls = 0, streamCalls = 0, handoffs = 0;
    SpeechPcmSource? staged;
    final engine = PhoneTurnEngine(
      openVad: () async => FakeVad(),
      asr: LocalAsr(
        modelDirectory: '/unused',
        verifyModels: false,
        runner: (_, _, _) async => "let's chat",
      ),
      tts: LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        verifyModels: false,
        runner: (_, _, _, _) async {
          wholeCalls++;
          return TtsWaveform(Float32List(480), 24000);
        },
        streamRunner: (_, _, _, _) {
          streamCalls++;
          return Stream.value(TtsWaveform(Float32List(480), 24000));
        },
      ),
      llm: OpenRouterDecisionClient(
        preset: '@preset/test',
        transport: FakeTransport(
          response('start_conversation', {'text': 'Hello!'}),
        ),
      ),
      readApiKey: () async => 'key',
    );
    engine.setCapabilities({'speech_v1', 'speech_stream_v1'});
    engine.setSpeechHandoff(() => handoffs++);
    engine.setStreamingSpeechSink((source) {
      staged = source;
      return true;
    });
    try {
      await engine.startTurn();
      await engine.addFrame(Uint8List(1920));
      final frame = await engine.addFrame(Uint8List(1920));
      expect(await frame.processing!(), isNull);
      expect(staged, isNotNull);
      expect(handoffs, 1);
      expect(
        streamCalls,
        0,
      ); // A source isn't opened until the device is ready.
      expect(wholeCalls, 0);
      final pcm = await staged!().toList();
      expect(streamCalls, 1);
      expect(pcm.single.length, 960);
      engine.speechCompleted(true);
    } finally {
      await engine.close();
    }
  });

  test(
    'explicit streaming rollback uses full PCM despite capability',
    () async {
      var wholeCalls = 0, streamCalls = 0, stageCalls = 0;
      final engine = PhoneTurnEngine(
        openVad: () async => FakeVad(),
        asr: LocalAsr(
          modelDirectory: '/unused',
          verifyModels: false,
          runner: (_, _, _) async => "let's chat",
        ),
        tts: LocalTts(
          modelDirectory: '/unused',
          speakerId: 27,
          verifyModels: false,
          runner: (_, _, _, _) async {
            wholeCalls++;
            return TtsWaveform(Float32List(480), 24000);
          },
          streamRunner: (_, _, _, _) {
            streamCalls++;
            return Stream.value(TtsWaveform(Float32List(480), 24000));
          },
        ),
        llm: OpenRouterDecisionClient(
          preset: '@preset/test',
          transport: FakeTransport(
            response('start_conversation', {'text': 'Hello!'}),
          ),
        ),
        readApiKey: () async => 'key',
        streamingEnabled: false,
      );
      engine.setCapabilities({'speech_v1', 'speech_stream_v1'});
      engine.setStreamingSpeechSink((source) {
        stageCalls++;
        return true;
      });
      try {
        await engine.startTurn();
        await engine.addFrame(Uint8List(1920));
        final frame = await engine.addFrame(Uint8List(1920));
        expect((await frame.processing!())!.length, 960);
        expect(wholeCalls, 1);
        expect(streamCalls, 0);
        expect(stageCalls, 0);
      } finally {
        await engine.close();
      }
    },
  );

  test('streaming without negotiated capability uses full PCM', () async {
    var wholeCalls = 0, streamCalls = 0;
    final engine = PhoneTurnEngine(
      openVad: () async => FakeVad(),
      asr: LocalAsr(
        modelDirectory: '/unused',
        verifyModels: false,
        runner: (_, _, _) async => "let's chat",
      ),
      tts: LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        verifyModels: false,
        runner: (_, _, _, _) async {
          wholeCalls++;
          return TtsWaveform(Float32List(480), 24000);
        },
        streamRunner: (_, _, _, _) {
          streamCalls++;
          return Stream.value(TtsWaveform(Float32List(480), 24000));
        },
      ),
      llm: OpenRouterDecisionClient(
        preset: '@preset/test',
        transport: FakeTransport(
          response('start_conversation', {'text': 'Hello!'}),
        ),
      ),
      readApiKey: () async => 'key',
    );
    engine.setCapabilities({'speech_v1'});
    engine.setStreamingSpeechSink((source) => true);
    try {
      await engine.startTurn();
      await engine.addFrame(Uint8List(1920));
      final frame = await engine.addFrame(Uint8List(1920));
      expect((await frame.processing!())!.length, 960);
      expect(wholeCalls, 1);
      expect(streamCalls, 0);
    } finally {
      await engine.close();
    }
  });

  test(
    'only complete VAD turn reaches validated decision and local TTS',
    () async {
      final vad = FakeVad();
      var asrCalls = 0, ttsCalls = 0;
      final transport = FakeTransport(
        response('start_conversation', {'text': 'Hello!'}),
      );
      final engine = PhoneTurnEngine(
        openVad: () async => vad,
        asr: LocalAsr(
          modelDirectory: '/unused',
          verifyModels: false,
          runner: (_, _, _) async {
            asrCalls++;
            return "let's chat";
          },
        ),
        tts: LocalTts(
          modelDirectory: '/unused',
          speakerId: 27,
          verifyModels: false,
          runner: (_, text, _, _) async {
            ttsCalls++;
            expect(text, 'Hello!');
            return TtsWaveform(Float32List(480), 24000);
          },
        ),
        llm: OpenRouterDecisionClient(
          preset: '@preset/test',
          transport: transport,
        ),
        readApiKey: () async => 'test-key',
      );
      try {
        await engine.startTurn();
        expect((await engine.addFrame(Uint8List(1920))).processing, isNull);
        expect(asrCalls, 0);
        final result = await engine.addFrame(Uint8List(1920));
        expect(vad.closed, isTrue);
        expect((await result.processing!())!.length, 960);
        expect(asrCalls, 1);
        expect(transport.calls, 1);
        expect(ttsCalls, 1);
      } finally {
        await engine.close();
      }
    },
  );

  test('negotiated rest is offered and clears active conversation', () async {
    final transport = SequenceTransport([
      response('start_conversation', {'text': 'Hello!'}),
      response('enter_rest', {}),
      response('react', {'emotion': 'happy'}),
    ]);
    var calls = 0;
    final engine = PhoneTurnEngine(
      openVad: () async => FakeVad(),
      asr: LocalAsr(
        modelDirectory: '/unused',
        verifyModels: false,
        runner: (_, _, _) async => ++calls == 1 ? "let's chat" : 'go to sleep',
      ),
      tts: LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        verifyModels: false,
        runner: (_, _, _, _) async => TtsWaveform(Float32List(480), 24000),
      ),
      llm: OpenRouterDecisionClient(
        preset: '@preset/test',
        transport: transport,
      ),
      readApiKey: () async => 'key',
    );
    Future<void> turn() async {
      await engine.startTurn();
      await engine.addFrame(Uint8List(1920));
      final item = await engine.addFrame(Uint8List(1920));
      await item.processing!();
    }

    try {
      engine.setCapabilities({'rest'});
      await turn();
      engine.speechCompleted(true);
      await turn();
      final tools = transport.requests[1]['tools'] as List;
      expect(tools.any((t) => t['function']['name'] == 'enter_rest'), isTrue);
      await turn();
      expect((transport.requests[2]['messages'] as List).length, 2);
      engine.setCapabilities({});
    } finally {
      await engine.close();
    }
  });

  test('without the trigger the provider cannot cause speech', () async {
    var ttsCalls = 0;
    final transport = FakeTransport(
      response('start_conversation', {'text': 'Hello!'}),
    );
    final engine = PhoneTurnEngine(
      openVad: () async => FakeVad(),
      asr: LocalAsr(
        modelDirectory: '/unused',
        verifyModels: false,
        runner: (_, _, _) async => 'hello there',
      ),
      tts: LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        verifyModels: false,
        runner: (_, _, _, _) async {
          ttsCalls++;
          return TtsWaveform(Float32List(480), 24000);
        },
      ),
      llm: OpenRouterDecisionClient(
        preset: '@preset/test',
        transport: transport,
      ),
      readApiKey: () async => 'test-key',
    );
    try {
      await engine.startTurn();
      await engine.addFrame(Uint8List(1920));
      final turn = await engine.addFrame(Uint8List(1920));
      await expectLater(turn.processing!(), throwsFormatException);
      expect(ttsCalls, 0);
    } finally {
      await engine.close();
    }
  });

  test('invalid decision does not invoke TTS', () async {
    var ttsCalls = 0;
    final engine = PhoneTurnEngine(
      openVad: () async => FakeVad(),
      asr: LocalAsr(
        modelDirectory: '/unused',
        verifyModels: false,
        runner: (_, _, _) async => 'hello',
      ),
      tts: LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        verifyModels: false,
        runner: (_, _, _, _) async {
          ttsCalls++;
          return TtsWaveform(Float32List(480), 24000);
        },
      ),
      llm: OpenRouterDecisionClient(
        preset: '@preset/test',
        transport: FakeTransport(
          response('speak_reply', {'text': 'invalid outside conversation'}),
        ),
      ),
      readApiKey: () async => 'test-key',
    );
    try {
      await engine.startTurn();
      await engine.addFrame(Uint8List(1920));
      final result = await engine.addFrame(Uint8List(1920));
      await expectLater(result.processing!(), throwsFormatException);
      expect(ttsCalls, 0);
    } finally {
      await engine.close();
    }
  });

  test(
    'cancellation during ASR never calls provider or returns stale speech',
    () async {
      final pending = Completer<String>();
      final transport = FakeTransport(
        response('speak_once', {'text': 'hello'}),
      );
      final engine = PhoneTurnEngine(
        openVad: () async => FakeVad(),
        asr: LocalAsr(
          modelDirectory: '/unused',
          verifyModels: false,
          runner: (_, _, _) => pending.future,
        ),
        tts: LocalTts(
          modelDirectory: '/unused',
          speakerId: 27,
          verifyModels: false,
          runner: (_, _, _, _) async => TtsWaveform(Float32List(480), 24000),
        ),
        llm: OpenRouterDecisionClient(
          preset: '@preset/test',
          transport: transport,
        ),
        readApiKey: () async => 'test-key',
      );
      try {
        await engine.startTurn();
        await engine.addFrame(Uint8List(1920));
        final result = await engine.addFrame(Uint8List(1920));
        final processing = result.processing!();
        await engine.cancelTurn();
        pending.complete('hello');
        await expectLater(processing, throwsA(isA<AsrCancelled>()));
        expect(transport.calls, 0);
      } finally {
        await engine.close();
      }
    },
  );
}
