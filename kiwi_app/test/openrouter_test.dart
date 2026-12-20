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

void main() {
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
}
