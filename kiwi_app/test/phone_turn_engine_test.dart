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

import 'support/pocket_tts_fake.dart';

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

class ControlledTransport implements DecisionTransport {
  Map<String, dynamic>? request;
  final Completer<Uint8List> responseCompleter = Completer<Uint8List>();
  bool cancelled = false;
  @override
  Future<Uint8List> post(String key, Uint8List body) {
    request = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
    return responseCompleter.future;
  }

  @override
  void cancel() {
    cancelled = true;
  }

  @override
  void close() {}
}

class PrewarmDecisionTransport
    implements DecisionTransport, PrewarmableTransport {
  final prewarmKeys = <String>[];
  final gate = Completer<void>();
  @override
  Future<void> prewarm(String apiKey) {
    prewarmKeys.add(apiKey);
    return gate.future;
  }

  @override
  Future<Uint8List> post(String key, Uint8List body) =>
      throw StateError('unused');

  @override
  void cancel() {}
  @override
  void close() {}
}

class PrewarmSpeechStreamTransport
    implements SpeechStreamTransport, PrewarmableTransport {
  final prewarmKeys = <String>[];
  final gate = Completer<void>();
  @override
  Future<void> prewarm(String apiKey) {
    prewarmKeys.add(apiKey);
    return gate.future;
  }

  @override
  Stream<Uint8List> postStream(String apiKey, Uint8List body) =>
      Stream.error(StateError('unused'));

  @override
  void cancel() {}
  @override
  void close() {}
}

class ControlledSpeechStreamTransport implements SpeechStreamTransport {
  final StreamController<Uint8List> controller = StreamController<Uint8List>();
  Map<String, dynamic>? request;
  bool cancelled = false;
  @override
  Stream<Uint8List> postStream(String apiKey, Uint8List body) {
    request = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
    return controller.stream;
  }

  void _add(Map<String, Object?> delta, String? finish) {
    controller.add(
      utf8.encode(
        'data: ${jsonEncode({
          'choices': [
            {'delta': delta, 'finish_reason': finish},
          ],
        })}\n\n',
      ),
    );
  }

  void addContent(String text) => _add({'content': text}, null);

  void finish() {
    _add({}, 'stop');
    controller.add(utf8.encode('data: [DONE]\n\n'));
    unawaited(controller.close());
  }

  void sendReply(String text) {
    addContent(text);
    finish();
  }

  @override
  void cancel() {
    cancelled = true;
  }

  @override
  void close() {}
}

class MultipleControlledSpeechStreamTransport implements SpeechStreamTransport {
  final requests = <Map<String, dynamic>>[];
  final controllers = <StreamController<Uint8List>>[];
  @override
  Stream<Uint8List> postStream(String apiKey, Uint8List body) {
    requests.add(jsonDecode(utf8.decode(body)) as Map<String, dynamic>);
    final controller = StreamController<Uint8List>();
    controllers.add(controller);
    return controller.stream;
  }

  void sendReply(int index, String text) {
    final c = controllers[index];
    c.add(
      utf8.encode(
        'data: ${jsonEncode({
          'choices': [
            {
              'delta': {'content': text},
              'finish_reason': null,
            },
          ],
        })}\n\n',
      ),
    );
    c.add(
      utf8.encode(
        'data: ${jsonEncode({
          'choices': [
            {'delta': {}, 'finish_reason': 'stop'},
          ],
        })}\n\n',
      ),
    );
    c.add(utf8.encode('data: [DONE]\n\n'));
    unawaited(c.close());
  }

  @override
  void cancel() {}

  @override
  void close() {}
}

class MultipleControlledTransport implements DecisionTransport {
  final requests = <Map<String, dynamic>>[];
  final completers = <Completer<Uint8List>>[];
  @override
  Future<Uint8List> post(String key, Uint8List body) {
    requests.add(jsonDecode(utf8.decode(body)) as Map<String, dynamic>);
    final completer = Completer<Uint8List>();
    completers.add(completer);
    return completer.future;
  }

  @override
  void cancel() {}

  @override
  void close() {}
}

Uint8List speechReply(String text) => Uint8List.fromList(
  utf8.encode(
    jsonEncode({
      'choices': [
        {
          'finish_reason': 'stop',
          'message': {'role': 'assistant', 'content': text},
        },
      ],
    }),
  ),
);

Future<void> until(bool Function() condition) async {
  for (var i = 0; i < 100 && !condition(); i++) {
    await Future<void>.delayed(Duration.zero);
  }
  expect(condition(), isTrue);
}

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
        final initialMessages = transport.requests[1]['messages'] as List;
        expect(initialMessages.length, 2);
        expect(
          initialMessages.first['content'],
          contains(jsonEncode(defaultKiwiPersonality)),
        );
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

  test(
    'speech starts and reaches TTS while tool action is still pending',
    () async {
      final action = ControlledTransport();
      final speech = ControlledSpeechStreamTransport();
      var handoffs = 0;
      final reactions = <PetDecision>[];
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
          runner: (_, _, _, _) async => TtsWaveform(Float32List(480), 24000),
          streamRunner: (_, _, _, _) =>
              Stream.value(TtsWaveform(Float32List(480), 24000)),
        ),
        llm: OpenRouterDecisionClient(
          preset: '@preset/test',
          transport: action,
        ),
        speechLlm: OpenRouterSpeechClient(
          preset: '@preset/test',
          streamTransport: speech,
        ),
        readApiKey: () async => 'key',
      );
      engine.setCapabilities({'speech_v1', 'speech_stream_v1'});
      engine.setSpeechHandoff(() => handoffs++);
      engine.setStreamingSpeechSink((source) {
        staged = source;
        return true;
      });
      engine.setReactionSink(reactions.add);
      try {
        await engine.startTurn();
        await engine.addFrame(Uint8List(1920));
        final frame = await engine.addFrame(Uint8List(1920));
        final processing = frame.processing!();
        await until(() => action.request != null && speech.request != null);
        expect(speech.request!.containsKey('tools'), isFalse);
        expect(speech.request!['stream'], isTrue);
        speech.sendReply('Hello there!');
        expect(await processing.timeout(const Duration(seconds: 2)), isNull);
        expect(staged, isNotNull);
        expect(handoffs, 1);
        expect(engine.hasInFlight, isTrue);
        expect(reactions, isEmpty);
        action.responseCompleter.complete(
          Uint8List.fromList(
            utf8.encode(response('react', {'emotion': 'happy'})),
          ),
        );
        await until(() => reactions.isNotEmpty);
        expect(reactions.single.name, 'react');
        expect(reactions.single.emotion, 'happy');
        final pcm = await staged!().toList();
        expect(pcm, isNotEmpty);
        engine.speechCompleted(true);
      } finally {
        await engine.close();
      }
    },
  );

  test(
    'first clause reaches TTS while the speech stream is still open',
    () async {
      final action = ControlledTransport();
      final speech = ControlledSpeechStreamTransport();
      final ttsClauses = <String>[];
      final pcm = <int>[];
      final firstAudio = Completer<void>();
      final audioDone = Completer<void>();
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
          runner: (_, _, _, _) async => TtsWaveform(Float32List(480), 24000),
          streamRunner: (_, text, _, _) {
            ttsClauses.add(text);
            return Stream.value(TtsWaveform(Float32List(480), 24000));
          },
        ),
        llm: OpenRouterDecisionClient(
          preset: '@preset/test',
          transport: action,
        ),
        speechLlm: OpenRouterSpeechClient(
          preset: '@preset/test',
          streamTransport: speech,
        ),
        readApiKey: () async => 'key',
      );
      engine.setCapabilities({'speech_v1', 'speech_stream_v1'});
      engine.setStreamingSpeechSink((source) {
        staged = source;
        return true;
      });
      StreamSubscription<Uint8List>? audio;
      try {
        await engine.startTurn();
        await engine.addFrame(Uint8List(1920));
        final frame = await engine.addFrame(Uint8List(1920));
        final processing = frame.processing!();
        await until(() => action.request != null && speech.request != null);
        expect(await processing.timeout(const Duration(seconds: 2)), isNull);
        expect(staged, isNotNull);
        audio = staged!().listen((chunk) {
          pcm.addAll(chunk);
          if (!firstAudio.isCompleted) firstAudio.complete();
        }, onDone: audioDone.complete);
        speech.addContent('First part is ready, ');
        await until(() => ttsClauses.isNotEmpty);
        expect(ttsClauses, ['First part is ready,']);
        await firstAudio.future.timeout(const Duration(seconds: 2));
        expect(pcm, isNotEmpty);
        // The response has not finished yet; the next clause is still pending.
        expect(ttsClauses.length, 1);
        speech.addContent('second part is here?');
        speech.finish();
        await until(() => ttsClauses.length == 2);
        expect(ttsClauses, ['First part is ready,', 'second part is here?']);
        await audioDone.future.timeout(const Duration(seconds: 2));
        expect(pcm.length, greaterThan(960));
        engine.speechCompleted(true);
      } finally {
        await audio?.cancel();
        await engine.close();
      }
    },
  );

  test('sleep action waits for active speech to finish', () async {
    final action = ControlledTransport();
    final speech = ControlledSpeechStreamTransport();
    final reactions = <PetDecision>[];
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
        streamRunner: (_, _, _, _) =>
            Stream.value(TtsWaveform(Float32List(480), 24000)),
      ),
      llm: OpenRouterDecisionClient(preset: '@preset/test', transport: action),
      speechLlm: OpenRouterSpeechClient(
        preset: '@preset/test',
        streamTransport: speech,
      ),
      readApiKey: () async => 'key',
      allowRest: true,
    );
    engine.setCapabilities({'speech_v1', 'speech_stream_v1', 'rest'});
    engine.setStreamingSpeechSink((_) => true);
    engine.setReactionSink(reactions.add);
    try {
      await engine.startTurn();
      await engine.addFrame(Uint8List(1920));
      final frame = await engine.addFrame(Uint8List(1920));
      final processing = frame.processing!();
      await until(() => action.request != null && speech.request != null);
      // Tool result can arrive first, but it cannot stop speech or act yet.
      action.responseCompleter.complete(
        Uint8List.fromList(utf8.encode(response('enter_rest', {}))),
      );
      speech.sendReply('Hello there!');
      expect(await processing.timeout(const Duration(seconds: 2)), isNull);
      expect(reactions, isEmpty);
      engine.speechCompleted(true);
      expect(reactions.single.name, 'enter_rest');
    } finally {
      await engine.close();
    }
  });

  test('end action waits for speech in an active conversation', () async {
    final action = MultipleControlledTransport();
    final speech = MultipleControlledSpeechStreamTransport();
    final reactions = <PetDecision>[];
    var asrCalls = 0;
    final engine = PhoneTurnEngine(
      openVad: () async => FakeVad(),
      asr: LocalAsr(
        modelDirectory: '/unused',
        verifyModels: false,
        runner: (_, _, _) async => ++asrCalls == 1 ? "let's chat" : 'end chat',
      ),
      tts: LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        verifyModels: false,
        runner: (_, _, _, _) async => TtsWaveform(Float32List(480), 24000),
        streamRunner: (_, _, _, _) =>
            Stream.value(TtsWaveform(Float32List(480), 24000)),
      ),
      llm: OpenRouterDecisionClient(preset: '@preset/test', transport: action),
      speechLlm: OpenRouterSpeechClient(
        preset: '@preset/test',
        streamTransport: speech,
      ),
      readApiKey: () async => 'key',
    );
    engine.setCapabilities({'speech_v1', 'speech_stream_v1'});
    engine.setStreamingSpeechSink((_) => true);
    engine.setReactionSink(reactions.add);
    Future<Uint8List?> startAndFinishTurn() async {
      await engine.startTurn();
      await engine.addFrame(Uint8List(1920));
      final frame = await engine.addFrame(Uint8List(1920));
      return frame.processing!();
    }

    try {
      final first = startAndFinishTurn();
      await until(
        () => action.requests.length == 1 && speech.requests.length == 1,
      );
      speech.sendReply(0, 'Hello there!');
      action.completers[0].complete(
        Uint8List.fromList(
          utf8.encode(response('react', {'emotion': 'happy'})),
        ),
      );
      expect(await first.timeout(const Duration(seconds: 2)), isNull);
      engine.speechCompleted(true);
      await Future<void>.delayed(Duration.zero);
      final second = startAndFinishTurn();
      await until(
        () => action.requests.length == 2 && speech.requests.length == 2,
      );
      action.completers[1].complete(
        Uint8List.fromList(utf8.encode(response('end_conversation', {}))),
      );
      speech.sendReply(1, 'Goodbye!');
      expect(await second.timeout(const Duration(seconds: 2)), isNull);
      expect(reactions.where((d) => d.name == 'end_conversation'), isEmpty);
      expect(engine.endCaptureRequested, isFalse);
      engine.speechCompleted(true);
      expect(reactions.last.name, 'end_conversation');
      expect(engine.endCaptureRequested, isTrue);
    } finally {
      await engine.close();
    }
  });

  test('active conversation ignores non-speech annotations without calls', () async {
    final action = FakeTransport(
      response('react', {'emotion': 'happy'}),
    );
    final speech = ControlledSpeechStreamTransport();
    var asrCalls = 0;
    final engine = PhoneTurnEngine(
      openVad: () async => FakeVad(),
      asr: LocalAsr(
        modelDirectory: '/unused',
        verifyModels: false,
        runner: (_, _, _) async => ++asrCalls == 1 ? "let's chat" : '(coughing)',
      ),
      tts: LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        verifyModels: false,
        runner: (_, _, _, _) async => TtsWaveform(Float32List(480), 24000),
        streamRunner: (_, _, _, _) =>
            Stream.value(TtsWaveform(Float32List(480), 24000)),
      ),
      llm: OpenRouterDecisionClient(preset: '@preset/test', transport: action),
      speechLlm: OpenRouterSpeechClient(
        preset: '@preset/test',
        streamTransport: speech,
      ),
      readApiKey: () async => 'key',
    );
    engine.setCapabilities({'speech_v1', 'speech_stream_v1'});
    engine.setStreamingSpeechSink((_) => true);
    try {
      await engine.startTurn();
      await engine.addFrame(Uint8List(1920));
      final first = await engine.addFrame(Uint8List(1920));
      final firstProcessing = first.processing!();
      await until(() => speech.request != null);
      speech.sendReply('Hello there!');
      expect(await firstProcessing.timeout(const Duration(seconds: 2)), isNull);
      engine.speechCompleted(true);
      expect(action.calls, 1);
      expect(speech.request, isNotNull);
      final secondRequest = speech.request;
      await engine.startTurn();
      await engine.addFrame(Uint8List(1920));
      final second = await engine.addFrame(Uint8List(1920));
      expect(await second.processing!().timeout(const Duration(seconds: 2)), isNull);
      expect(action.calls, 1);
      expect(identical(speech.request, secondRequest), isTrue);
      expect(asrCalls, 2);
    } finally {
      await engine.close();
    }
  });

  test('startTurn prewarms both provider transports without blocking', () async {
    final action = PrewarmDecisionTransport();
    final speech = PrewarmSpeechStreamTransport();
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
      llm: OpenRouterDecisionClient(preset: '@preset/test', transport: action),
      speechLlm: OpenRouterSpeechClient(
        preset: '@preset/test',
        streamTransport: speech,
      ),
      readApiKey: () async => 'key',
    );
    try {
      await engine.startTurn().timeout(const Duration(seconds: 1));
      await until(
        () =>
            action.prewarmKeys.isNotEmpty && speech.prewarmKeys.isNotEmpty,
      );
      expect(action.prewarmKeys, ['key']);
      expect(speech.prewarmKeys, ['key']);
      await engine.cancelTurn();
    } finally {
      action.gate.complete();
      speech.gate.complete();
      await engine.close();
    }
  });

  test(
    'negotiated devices without speech never request a spoken reply',
    () async {
      final speech = ControlledSpeechStreamTransport();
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
          transport: FakeTransport(response('react', {'emotion': 'happy'})),
        ),
        speechLlm: OpenRouterSpeechClient(
          preset: '@preset/test',
          streamTransport: speech,
        ),
        readApiKey: () async => 'key',
      );
      engine.setCapabilities({'rest'});
      try {
        await engine.startTurn();
        await engine.addFrame(Uint8List(1920));
        final frame = await engine.addFrame(Uint8List(1920));
        expect(await frame.processing!(), isNull);
        expect(speech.request, isNull);
      } finally {
        await engine.close();
      }
    },
  );

  test('an action request failure does not block speech generation', () async {
    final action = ControlledTransport();
    final speech = ControlledSpeechStreamTransport();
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
        runner: (_, _, _, _) async => TtsWaveform(Float32List(480), 24000),
        streamRunner: (_, _, _, _) =>
            Stream.value(TtsWaveform(Float32List(480), 24000)),
      ),
      llm: OpenRouterDecisionClient(preset: '@preset/test', transport: action),
      speechLlm: OpenRouterSpeechClient(
        preset: '@preset/test',
        streamTransport: speech,
      ),
      readApiKey: () async => 'key',
    );
    engine.setCapabilities({'speech_v1', 'speech_stream_v1'});
    engine.setStreamingSpeechSink((source) {
      staged = source;
      return true;
    });
    try {
      await engine.startTurn();
      await engine.addFrame(Uint8List(1920));
      final frame = await engine.addFrame(Uint8List(1920));
      final processing = frame.processing!();
      await until(() => action.request != null && speech.request != null);
      action.responseCompleter.completeError(StateError('action unavailable'));
      speech.sendReply('Still speaking!');
      expect(await processing.timeout(const Duration(seconds: 2)), isNull);
      expect(staged, isNotNull);
      expect((await staged!().toList()).expand((c) => c), isNotEmpty);
    } finally {
      await engine.close();
    }
  });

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
      engine.setCapabilities({'rest', 'speech_v1'});
      await turn();
      engine.speechCompleted(true);
      await turn();
      final tools = transport.requests[1]['tools'] as List;
      expect(tools.any((t) => t['function']['name'] == 'enter_rest'), isTrue);
      await turn();
      expect((transport.requests[2]['messages'] as List).length, 2);
      engine.setCapabilities({'speech_v1'});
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

  test(
    'pocket speech waits for complete streamed text then streams once',
    () async {
      final action = ControlledTransport();
      final speech = ControlledSpeechStreamTransport();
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
      final engine = PhoneTurnEngine(
        openVad: () async => FakeVad(),
        asr: LocalAsr(
          modelDirectory: '/unused',
          verifyModels: false,
          runner: (_, _, _) async => "let's chat",
        ),
        tts: tts,
        llm: OpenRouterDecisionClient(
          preset: '@preset/test',
          transport: action,
        ),
        speechLlm: OpenRouterSpeechClient(
          preset: '@preset/test',
          streamTransport: speech,
        ),
        readApiKey: () async => 'key',
      );
      SpeechPcmSource? staged;
      final got = <int>[];
      final audioDone = Completer<void>();
      engine.setCapabilities({'speech_v1', 'speech_stream_v1'});
      engine.setStreamingSpeechSink((source) {
        staged = source;
        return true;
      });
      try {
        await tts.prepare();
        await engine.startTurn();
        await engine.addFrame(Uint8List(1920));
        final frame = await engine.addFrame(Uint8List(1920));
        final processing = frame.processing!();
        await until(() => action.request != null && speech.request != null);
        expect(await processing.timeout(const Duration(seconds: 2)), isNull);
        expect(staged, isNotNull);
        final subscription = staged!().listen(
          got.addAll,
          onError: audioDone.completeError,
          onDone: audioDone.complete,
        );
        await Future<void>.delayed(Duration.zero);
        expect(fake.requests, isEmpty);
        speech.addContent('First part, ');
        await Future<void>.delayed(Duration.zero);
        expect(fake.requests, isEmpty);
        speech.addContent('second part!');
        speech.finish();
        await until(() => fake.requests.isNotEmpty);
        expect(fake.requests.single.text, 'First part, second part!');
        chunks.add(Float32List.fromList([0.25, -0.25]));
        await chunks.close();
        await audioDone.future.timeout(const Duration(seconds: 2));
        expect(got.length, 4);
        action.responseCompleter.complete(
          Uint8List.fromList(
            utf8.encode(response('react', {'emotion': 'happy'})),
          ),
        );
        engine.speechCompleted(true);
        await subscription.cancel();
      } finally {
        await engine.close();
      }
    },
  );

  test('pocket fallback propagates provider failure', () async {
    final speech = ControlledSpeechStreamTransport();
    final tts = LocalTts(
      modelDirectory: '/unused',
      speakerId: 27,
      verifyModels: false,
      pocketModelDirectory: '/pocket',
      pocketClient: FakePocketTts(),
    );
    final engine = PhoneTurnEngine(
      openVad: () async => FakeVad(),
      asr: LocalAsr(
        modelDirectory: '/unused',
        verifyModels: false,
        runner: (_, _, _) async => "let's chat",
      ),
      tts: tts,
      llm: OpenRouterDecisionClient(
        preset: '@preset/test',
        transport: FakeTransport(response('react', {'emotion': 'happy'})),
      ),
      speechLlm: OpenRouterSpeechClient(
        preset: '@preset/test',
        streamTransport: speech,
      ),
      readApiKey: () async => 'key',
    );
    engine.setCapabilities({'speech_v1'});
    try {
      await tts.prepare();
      await engine.startTurn();
      await engine.addFrame(Uint8List(1920));
      final frame = await engine.addFrame(Uint8List(1920));
      final result = frame.processing!();
      final failure = expectLater(result, throwsA(isA<StateError>()));
      await until(() => speech.request != null);
      speech.controller.addError(StateError('provider unavailable'));
      await failure;
    } finally {
      await engine.close();
    }
  });

  test(
    'pocket complete fallback synthesizes the validated full reply',
    () async {
      final fake = FakePocketTts();
      final speech = ControlledSpeechStreamTransport();
      final tts = LocalTts(
        modelDirectory: '/unused',
        speakerId: 27,
        verifyModels: false,
        pocketModelDirectory: '/pocket',
        pocketClient: fake,
        robotStrength: 0,
      );
      final engine = PhoneTurnEngine(
        openVad: () async => FakeVad(),
        asr: LocalAsr(
          modelDirectory: '/unused',
          verifyModels: false,
          runner: (_, _, _) async => "let's chat",
        ),
        tts: tts,
        llm: OpenRouterDecisionClient(
          preset: '@preset/test',
          transport: FakeTransport(response('react', {'emotion': 'happy'})),
        ),
        speechLlm: OpenRouterSpeechClient(
          preset: '@preset/test',
          streamTransport: speech,
        ),
        readApiKey: () async => 'key',
      );
      engine.setCapabilities({'speech_v1'});
      engine.setStreamingSpeechSink((_) => false);
      try {
        await tts.prepare();
        await engine.startTurn();
        await engine.addFrame(Uint8List(1920));
        final frame = await engine.addFrame(Uint8List(1920));
        final processing = frame.processing!();
        await until(() => speech.request != null);
        speech.sendReply('A complete reply.');
        final pcm = await processing.timeout(const Duration(seconds: 2));
        expect(pcm, isNotNull);
        expect(pcm!.length, 8);
        expect(fake.requests.single.text, 'A complete reply.');
        engine.speechCompleted(true);
      } finally {
        await engine.close();
      }
    },
  );
}
