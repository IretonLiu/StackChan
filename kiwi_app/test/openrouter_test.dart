import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/openrouter.dart';
import 'package:kiwi_companion/pet_backend/strict_json.dart';

class FakeTransport implements DecisionTransport {
  FakeTransport(this.reply);
  Future<Uint8List> Function() reply;
  Map? request;
  bool cancelled = false;
  @override
  Future<Uint8List> post(String key, Uint8List body) {
    request = jsonDecode(utf8.decode(body)) as Map;
    return reply();
  }

  @override
  void cancel() {
    cancelled = true;
  }

  @override
  void close() {}
}

Uint8List reply(
  String name,
  String arguments, {
  String reason = 'tool_calls',
  String? prose,
}) => Uint8List.fromList(
  utf8.encode(
    jsonEncode({
      'choices': [
        {
          'finish_reason': reason,
          'message': {
            'content': prose,
            'tool_calls': [
              {
                'type': 'function',
                'function': {'name': name, 'arguments': arguments},
              },
            ],
          },
        },
      ],
    }),
  ),
);

class FakeSpeechStreamTransport implements SpeechStreamTransport {
  FakeSpeechStreamTransport(this.chunks, {this.stream});
  final List<String> chunks;
  final Stream<Uint8List>? stream;
  Map<String, dynamic>? request;
  bool cancelled = false;
  @override
  Stream<Uint8List> postStream(String apiKey, Uint8List body) {
    request = jsonDecode(utf8.decode(body)) as Map<String, dynamic>;
    return stream ??
        Stream.fromIterable(chunks.map((chunk) => utf8.encode(chunk)));
  }

  @override
  void cancel() {
    cancelled = true;
  }

  @override
  void close() {}
}

String speechDelta(String? content, {String? finish, Object? toolCalls}) {
  final delta = <String, Object>{};
  if (content != null) delta['content'] = content;
  if (toolCalls != null) delta['tool_calls'] = toolCalls;
  return 'data: ${jsonEncode({
    'choices': [
      {'delta': delta, 'finish_reason': finish},
    ],
  })}\n\n';
}

Uint8List speechReply(
  String? content, {
  String reason = 'stop',
  Object? calls,
}) => Uint8List.fromList(
  utf8.encode(
    jsonEncode({
      'choices': [
        {
          'finish_reason': reason,
          'message': {
            'role': 'assistant',
            'content': content,
            'tool_calls': calls,
          },
        },
      ],
    }),
  ),
);

class PrewarmSpeechTransport
    implements SpeechStreamTransport, PrewarmableTransport {
  final keys = <String>[];
  final bool fail;
  PrewarmSpeechTransport({this.fail = false});
  @override
  Future<void> prewarm(String apiKey) async {
    keys.add(apiKey);
    if (fail) throw StateError('offline');
  }

  @override
  Stream<Uint8List> postStream(String apiKey, Uint8List body) =>
      const Stream.empty();

  @override
  void cancel() {}
  @override
  void close() {}
}

void main() {
  test('rejects an unterminated SSE response before line splitting', () async {
    final transport = FakeSpeechStreamTransport(
      [],
      stream: Stream.fromIterable([
        Uint8List(128 * 1024),
        Uint8List(128 * 1024 + 1),
      ]),
    );
    final client = OpenRouterSpeechClient(
      preset: '@preset/test',
      streamTransport: transport,
    );
    await expectLater(
      client
          .streamText(
            apiKey: 'test-key',
            finalTranscript: 'hello',
            inConversation: false,
          )
          .toList(),
      throwsA(isA<FormatException>()),
    );
    client.close();
  });
  test(
    'independent speech request has no tools and uses plain content',
    () async {
      final transport = FakeTransport(
        () async => speechReply('  Hello there!  '),
      );
      final speech = OpenRouterSpeechClient(
        preset: '@preset/approved',
        transport: transport,
      );
      final text = await speech.generate(
        apiKey: 'test-key',
        finalTranscript: 'Hello',
        inConversation: true,
        history: const [
          ConversationMessage('user', 'Hi'),
          ConversationMessage('assistant', 'Hey'),
        ],
        personality: 'Kiwi is curious.',
      );
      expect(text, 'Hello there!');
      expect(transport.request!.containsKey('tools'), isFalse);
      expect(transport.request!.containsKey('tool_choice'), isFalse);
      expect(transport.request!['max_tokens'], 512);
      expect(
        () =>
            OpenRouterSpeechClient(preset: 'not-a-model', transport: transport),
        throwsArgumentError,
      );
      final direct = OpenRouterSpeechClient(
        preset: 'mistralai/mistral-small-2603',
        transport: transport,
      );
      expect(direct.preset, 'mistralai/mistral-small-2603');
      direct.close();
      final messages = transport.request!['messages'] as List;
      expect(messages.length, 4);
      expect(messages[1]['content'], 'Hi');
      expect(messages[2]['content'], 'Hey');
      expect(messages[3]['content'], 'Hello');
      expect(messages.first['content'], contains('tool calls'));
      expect(messages.first['content'], contains('Kiwi is curious.'));
      speech.close();
    },
  );

  test('speech stream yields clauses before the stream finishes', () async {
    final bytes = StreamController<Uint8List>();
    final transport = FakeSpeechStreamTransport(const [], stream: bytes.stream);
    final speech = OpenRouterSpeechClient(
      preset: 'mistralai/mistral-small-2603',
      streamTransport: transport,
    );
    final iterator = StreamIterator(
      speech.streamClauses(
        apiKey: 'test-key',
        finalTranscript: 'Hello',
        inConversation: true,
      ),
    );
    try {
      final first = iterator.moveNext();
      bytes.add(utf8.encode(speechDelta('Hello there, friend, ')));
      expect(await first.timeout(const Duration(seconds: 2)), isTrue);
      expect(iterator.current, 'Hello there, friend,');
      expect(transport.request!['stream'], isTrue);
      expect(transport.request!.containsKey('tools'), isFalse);
      expect(transport.request!['max_tokens'], 512);
      final second = iterator.moveNext();
      bytes.add(utf8.encode(speechDelta('how are you?')));
      bytes.add(utf8.encode(speechDelta(null, finish: 'stop')));
      bytes.add(utf8.encode('data: [DONE]\n\n'));
      await bytes.close();
      expect(await second.timeout(const Duration(seconds: 2)), isTrue);
      expect(iterator.current, 'how are you?');
      expect(await iterator.moveNext(), isFalse);
    } finally {
      await iterator.cancel();
      await bytes.close();
      speech.close();
    }
  });

  test('speech stream allows long multi-clause replies', () async {
    final longReply = OpenRouterSpeechClient(
      preset: 'mistralai/mistral-small-2603',
      streamTransport: FakeSpeechStreamTransport([
        speechDelta('One two three four five six, '),
        speechDelta('seven eight nine ten eleven twelve thirteen '),
        speechDelta(
          'fourteen, fifteen sixteen seventeen eighteen nineteen twenty.',
        ),
        speechDelta(null, finish: 'stop'),
        'data: [DONE]\n\n',
      ]),
    );
    final clauses = await longReply
        .streamClauses(
          apiKey: 'test-key',
          finalTranscript: 'Hello',
          inConversation: true,
        )
        .toList();
    expect(clauses.length, 3);
    expect(clauses.join(' ').split(' ').length, 20);
    longReply.close();

    final incomplete = OpenRouterSpeechClient(
      preset: 'mistralai/mistral-small-2603',
      streamTransport: FakeSpeechStreamTransport([
        speechDelta('Hello there!'),
        'data: [DONE]\n\n',
      ]),
    );
    await expectLater(
      incomplete
          .streamClauses(
            apiKey: 'test-key',
            finalTranscript: 'Hello',
            inConversation: true,
          )
          .toList(),
      throwsFormatException,
    );
    incomplete.close();

    final toolCall = OpenRouterSpeechClient(
      preset: 'mistralai/mistral-small-2603',
      streamTransport: FakeSpeechStreamTransport([
        speechDelta(
          'Hello',
          toolCalls: [
            {'type': 'function'},
          ],
        ),
        speechDelta(null, finish: 'stop'),
      ]),
    );
    await expectLater(
      toolCall
          .streamClauses(
            apiKey: 'test-key',
            finalTranscript: 'Hello',
            inConversation: true,
          )
          .toList(),
      throwsFormatException,
    );
    toolCall.close();
  });

  test(
    'speech reply rejects tool calls, truncation and invalid text',
    () async {
      for (final bytes in [
        speechReply('hello', calls: []),
        speechReply(
          'hello',
          calls: [
            {'type': 'function'},
          ],
        ),
        speechReply('hello', reason: 'length'),
        speechReply(''),
        speechReply('x' * 4097),
        speechReply('bad\u0001'),
        Uint8List.fromList(utf8.encode('{"choices":[],"choices":[]}')),
      ]) {
        final speech = OpenRouterSpeechClient(
          preset: '@preset/approved',
          transport: FakeTransport(() async => bytes),
        );
        await expectLater(
          speech.generate(
            apiKey: 'test-key',
            finalTranscript: 'Hello',
            inConversation: true,
          ),
          throwsFormatException,
        );
        speech.close();
      }
    },
  );

  test(
    'action-only request excludes speech tools and speech replies',
    () async {
      final transport = FakeTransport(
        () async => reply('react', '{"emotion":"happy"}'),
      );
      final client = OpenRouterDecisionClient(
        preset: '@preset/approved',
        transport: transport,
      );
      final result = await client.decideAction(
        apiKey: 'test-key',
        finalTranscript: 'Hello',
        allowRest: true,
        inConversation: true,
      );
      expect(result.name, 'react');
      expect(transport.request!['max_tokens'], 512);
      final tools = transport.request!['tools'] as List;
      final names = tools.map((t) => t['function']['name']).toList();
      expect(
        names,
        containsAll(['react', 'ignore_turn', 'enter_rest', 'end_conversation']),
      );
      expect(names, isNot(contains('speak_reply')));
      expect(names, isNot(contains('start_conversation')));
      expect(names, isNot(contains('speak_once')));
      final speech = FakeTransport(
        () async => reply('speak_reply', '{"text":"hello"}'),
      );
      final rejecting = OpenRouterDecisionClient(
        preset: '@preset/approved',
        transport: speech,
      );
      await expectLater(
        rejecting.decideAction(
          apiKey: 'test-key',
          finalTranscript: 'Hello',
          allowRest: false,
          inConversation: true,
        ),
        throwsFormatException,
      );
      client.close();
      rejecting.close();
    },
  );

  test('strict JSON rejects duplicate and escaped-duplicate keys', () {
    expect(() => decodeStrictJson('{"a":1,"a":2}'), throwsFormatException);
    expect(
      () => decodeStrictJson(r'{"a":1,"\u0061":2}'),
      throwsFormatException,
    );
    expect(() => decodeStrictJson('{"a":NaN}'), throwsFormatException);
    expect(() => decodeStrictJson('[1,]'), throwsFormatException);
    expect(decodeStrictJson('{"a": [1, true, null]}'), {
      'a': [1, true, null],
    });
  });

  test(
    'sends privacy restrictions and returns one validated speech decision',
    () async {
      final transport = FakeTransport(
        () async => reply(
          'start_conversation',
          '{"text":"  Hello,   friend!  "}',
          prose: 'not spoken',
        ),
      );
      final client = OpenRouterDecisionClient(
        preset: '@preset/approved',
        transport: transport,
      );
      final result = await client.decide(
        apiKey: 'test-key',
        finalTranscript: 'Please chat',
        allowRest: true,
        allowSpeech: true,
        inConversation: false,
      );
      expect(result.name, 'start_conversation');
      expect(result.text, 'Hello, friend!');
      expect(transport.request!['model'], '@preset/approved');
      expect(transport.request!['provider'], {
        'data_collection': 'deny',
        'zdr': true,
      });
      expect(transport.request!['stream'], false);
      expect(transport.request!['parallel_tool_calls'], false);
      expect(transport.request!['tool_choice'], 'required');
      expect(transport.request!['max_tokens'], 256);
      final tools = transport.request!['tools'] as List;
      final prompt =
          (transport.request!['messages'] as List).first['content'] as String;
      expect(prompt, contains('The phrase lets chat was heard'));
      expect(prompt, contains('at most 12 words'));
      expect(tools.any((t) => t['function']['name'] == 'search_web'), isFalse);
      expect(jsonEncode(transport.request), isNot(contains('test-key')));
      client.close();
    },
  );

  test(
    'rejects truncated, duplicate, disallowed and malformed decisions',
    () async {
      final cases = <Uint8List>[
        reply('react', '{"emotion":"happy"}', reason: 'length'),
        reply('react', '{"emotion":"happy","emotion":"angry"}'),
        reply('react', '{"emotion":"happy","extra":true}'),
        reply('react', '{"emotion":"unknown"}'),
        reply('enter_rest', '{}'),
        reply('speak_reply', '{"text":"hello"}'),
        reply('speak_once', '{"text":"hello\\u0001"}'),
        reply('speak_once', jsonEncode({'text': 'x' * 161})),
        reply('search_web', '{"query":"weather"}'),
        Uint8List.fromList(utf8.encode('{"choices":[],"choices":[]}')),
        Uint8List(65537),
      ];
      for (final bytes in cases) {
        final client = OpenRouterDecisionClient(
          preset: '@preset/approved',
          transport: FakeTransport(() async => bytes),
        );
        await expectLater(
          client.decide(
            apiKey: 'test-key',
            finalTranscript: 'hello',
            allowRest: false,
            allowSpeech: true,
            inConversation: false,
          ),
          throwsFormatException,
        );
        client.close();
      }
    },
  );

  test(
    'only one active request; cancellation discards a late valid result',
    () async {
      final completer = Completer<Uint8List>();
      final transport = FakeTransport(() => completer.future);
      final client = OpenRouterDecisionClient(
        preset: '@preset/approved',
        transport: transport,
      );
      final pending = client.decide(
        apiKey: 'test-key',
        finalTranscript: 'hello',
        allowRest: false,
        allowSpeech: false,
        inConversation: false,
      );
      await expectLater(
        client.decide(
          apiKey: 'test-key',
          finalTranscript: 'again',
          allowRest: false,
          allowSpeech: false,
          inConversation: false,
        ),
        throwsStateError,
      );
      client.cancel();
      completer.complete(reply('react', '{"emotion":"happy"}'));
      await expectLater(pending, throwsA(isA<DecisionCancelled>()));
      expect(transport.cancelled, isTrue);
      client.close();
    },
  );

  test('conversation and preset constraints fail closed', () async {
    expect(
      () => OpenRouterDecisionClient(preset: 'unapproved-model'),
      throwsArgumentError,
    );
    final client = OpenRouterDecisionClient(
      preset: '@preset/approved',
      transport: FakeTransport(() async => reply('ignore_turn', '{}')),
    );
    await expectLater(
      client.decide(
        apiKey: 'test-key',
        finalTranscript: 'hello',
        allowRest: false,
        allowSpeech: false,
        inConversation: true,
      ),
      throwsArgumentError,
    );
    await expectLater(
      client.decide(
        apiKey: 'test-key',
        finalTranscript: 'hello',
        allowRest: false,
        allowSpeech: false,
        inConversation: false,
        history: [const ConversationMessage('user', 'old')],
      ),
      throwsArgumentError,
    );
    client.close();
  });

  test(
    'speech stream text yields raw deltas without clause splitting',
    () async {
      final bytes = StreamController<Uint8List>();
      final transport = FakeSpeechStreamTransport([], stream: bytes.stream);
      final speech = OpenRouterSpeechClient(
        preset: 'mistralai/mistral-small-2603',
        streamTransport: transport,
      );
      final iterator = StreamIterator(
        speech.streamText(
          apiKey: 'test-key',
          finalTranscript: 'Hello',
          inConversation: true,
        ),
      );
      try {
        final first = iterator.moveNext();
        bytes.add(utf8.encode(speechDelta('Hello there, friend, ')));
        expect(await first.timeout(const Duration(seconds: 2)), isTrue);
        expect(iterator.current, 'Hello there, friend, ');
        expect(transport.request!['stream'], isTrue);
        expect(transport.request!.containsKey('tools'), isFalse);
        final second = iterator.moveNext();
        bytes.add(utf8.encode(speechDelta('how are you?')));
        bytes.add(utf8.encode(speechDelta(null, finish: 'stop')));
        bytes.add(utf8.encode('data: [DONE]\n\n'));
        unawaited(bytes.close());
        expect(await second.timeout(const Duration(seconds: 2)), isTrue);
        expect(iterator.current, 'how are you?');
        expect(await iterator.moveNext(), isFalse);
      } finally {
        await iterator.cancel();
        await bytes.close();
        speech.close();
      }
    },
  );

  test(
    'speech stream text rejects empty, incomplete and oversized text',
    () async {
      for (final chunks in [
        [
          speechDelta('   '),
          speechDelta(null, finish: 'stop'),
          'data: [DONE]\n\n',
        ],
        [speechDelta('Hello'), 'data: [DONE]\n\n'],
        [
          speechDelta('a' * 3000),
          speechDelta('b' * 3000),
          speechDelta(null, finish: 'stop'),
          'data: [DONE]\n\n',
        ],
      ]) {
        final speech = OpenRouterSpeechClient(
          preset: 'mistralai/mistral-small-2603',
          streamTransport: FakeSpeechStreamTransport(chunks),
        );
        await expectLater(
          speech
              .streamText(
                apiKey: 'test-key',
                finalTranscript: 'Hello',
                inConversation: true,
              )
              .toList(),
          throwsFormatException,
        );
        speech.close();
      }
    },
  );
  test('speech provider prewarm is best effort and sends no request body', () async {
    final warm = PrewarmSpeechTransport();
    final client = OpenRouterSpeechClient(
      preset: '@preset/test',
      streamTransport: warm,
    );
    await client.prewarm('key-123');
    expect(warm.keys, ['key-123']);
    client.close();

    final failing = PrewarmSpeechTransport(fail: true);
    final failingClient = OpenRouterSpeechClient(
      preset: '@preset/test',
      streamTransport: failing,
    );
    await failingClient.prewarm('key-123');
    expect(failing.keys, ['key-123']);
    failingClient.close();
  });


}
