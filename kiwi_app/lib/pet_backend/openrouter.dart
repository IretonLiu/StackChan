import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';

import 'strict_json.dart';

const _emotions = [
  'idle',
  'happy',
  'curious',
  'startled',
  'sleepy',
  'sad',
  'excited',
  'angry',
  'listening',
  'thinking',
];
const _endpoint = 'https://openrouter.ai/api/v1/chat/completions';

class PetDecision {
  const PetDecision._(this.name, {this.text, this.emotion});
  final String name;
  final String? text, emotion;
}

class ConversationMessage {
  const ConversationMessage(this.role, this.content);
  final String role, content;
}

/// Provider transport is injectable for offline tests. Production uses only the
/// fixed HTTPS OpenRouter endpoint and the platform certificate trust store.
abstract interface class DecisionTransport {
  Future<Uint8List> post(String apiKey, Uint8List body);
  void cancel();
  void close();
}

class OpenRouterHttpsTransport implements DecisionTransport {
  HttpClient? _client;
  HttpClientRequest? _request;
  int _generation = 0;

  @override
  Future<Uint8List> post(String apiKey, Uint8List body) async {
    final generation = _generation;
    final timer = Stopwatch()..start();
    final client = _client ??= HttpClient()
      ..connectionTimeout = const Duration(seconds: 10);
    Future<Uint8List> send() async {
      final request = await client.postUrl(Uri.parse(_endpoint));
      if (generation != _generation) throw const DecisionCancelled();
      _request = request;
      request.followRedirects = false;
      request.headers.contentType = ContentType.json;
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $apiKey');
      request.add(body);
      final response = await request.close();
      final headersMs = timer.elapsedMilliseconds;
      if (response.statusCode != 200) {
        // Status is safe to log; never log provider bodies or credentials.
        debugPrint('KIWI_PROVIDER: http_status=${response.statusCode}');
        await response.drain<void>();
        throw OpenRouterException(
          'Provider returned HTTP ${response.statusCode}.',
        );
      }
      final result = BytesBuilder(copy: false);
      int? firstByteMs;
      await for (final chunk in response) {
        if (chunk.isNotEmpty) firstByteMs ??= timer.elapsedMilliseconds;
        if (result.length + chunk.length > 65536) {
          throw const FormatException('Provider response too large.');
        }
        result.add(chunk);
      }
      if (generation != _generation) throw const DecisionCancelled();
      debugPrint(
        'KIWI_TIMING: provider_headers_ms=$headersMs '
        'first_byte_ms=${firstByteMs ?? -1} complete_ms=${timer.elapsedMilliseconds} '
        'bytes=${result.length}',
      );
      return result.takeBytes();
    }

    try {
      return await send().timeout(
        const Duration(seconds: 45),
        onTimeout: () {
          cancel();
          throw const OpenRouterException('Provider request timed out.');
        },
      );
    } finally {
      _request = null;
    }
  }

  @override
  void cancel() {
    _generation++;
    _request?.abort();
    _request = null;
    _client?.close(force: true);
    _client = null;
  }

  @override
  void close() => cancel();
}

class OpenRouterException implements Exception {
  const OpenRouterException(this.message);
  final String message;
  @override
  String toString() => message;
}

class DecisionCancelled implements Exception {
  const DecisionCancelled();
}

/// One fully validated tool decision per final transcript. No streaming,
/// speculative speech, web search or arbitrary model/provider fallback.
class OpenRouterDecisionClient {
  OpenRouterDecisionClient({required this.preset, DecisionTransport? transport})
    : _transport = transport ?? OpenRouterHttpsTransport() {
    if (!RegExp(r'^@preset/[A-Za-z0-9_-]{1,128}$').hasMatch(preset)) {
      throw ArgumentError(
        'An operator-approved OpenRouter preset is required.',
      );
    }
  }
  final String preset;
  final DecisionTransport _transport;
  bool _busy = false;
  bool _closed = false;
  int _generation = 0;

  Future<PetDecision> decide({
    required String apiKey,
    required String finalTranscript,
    required bool allowRest,
    required bool allowSpeech,
    required bool inConversation,
    List<ConversationMessage> history = const [],
    bool forceConversationStart = false,
    String personality = 'Kiwi is a small, curious robot companion. Use short, playful, slightly quirky robot-like wording.',
  }) async {
    if (_closed) throw StateError('Client closed.');
    if (_busy) throw StateError('A decision is already in progress.');
    if (apiKey.isEmpty ||
        apiKey.length > 512 ||
        apiKey.contains(RegExp(r'[\x00-\x20\x7f]')) ||
        finalTranscript.trim().isEmpty ||
        finalTranscript.runes.length > 512 ||
        personality.runes.length > 512 ||
        (inConversation && !allowSpeech) ||
        (forceConversationStart && (!allowSpeech || inConversation)) ||
        history.length > 8 ||
        (!inConversation && history.isNotEmpty) ||
        history.any(
          (m) =>
              !{'user', 'assistant'}.contains(m.role) ||
              m.content.runes.length > 512,
        )) {
      throw ArgumentError('Invalid bounded decision input.');
    }
    final generation = _generation;
    final tools = _tools(
      allowRest: allowRest,
      allowSpeech: allowSpeech,
      inConversation: inConversation,
    );
    final body = {
      'model': preset,
      'messages': [
        {
          'role': 'system',
          'content': _prompt(
            allowRest: allowRest,
            allowSpeech: allowSpeech,
            inConversation: inConversation,
            personality: personality,
          ),
        },
        ...history.map((m) => {'role': m.role, 'content': m.content}),
        {'role': 'user', 'content': finalTranscript},
      ],
      'stream': false,
      'max_tokens': 256,
      'tools': tools,
      'parallel_tool_calls': false,
      'tool_choice': forceConversationStart
          ? {
              'type': 'function',
              'function': {'name': 'start_conversation'},
            }
          : 'required',
      'provider': {'data_collection': 'deny', 'zdr': true},
    };
    _busy = true;
    try {
      final response = await _transport.post(
        apiKey,
        Uint8List.fromList(utf8.encode(jsonEncode(body))),
      );
      if (_closed || generation != _generation) throw const DecisionCancelled();
      if (response.length > 65536) {
        throw const FormatException('Provider response too large.');
      }
      try {
        final decision = _parseResponse(
          utf8.decode(response),
          allowRest: allowRest,
          allowSpeech: allowSpeech,
          inConversation: inConversation,
        );
        if (forceConversationStart && decision.name != 'start_conversation') {
          throw const FormatException('Unsupported decision.');
        }
        return decision;
      } on FormatException catch (error) {
        // Only log fixed validation categories, never provider output.
        const categories = {
          'Invalid provider choice.',
          'Incomplete provider decision.',
          'Invalid provider content.',
          'Expected one tool call.',
          'Invalid tool call.',
          'Invalid tool arguments.',
          'Invalid speech.',
          'Unsupported decision.',
        };
        stderr.writeln(
          'KIWI_DECISION: ${categories.contains(error.message) ? error.message : 'Invalid response encoding or JSON.'}',
        );
        rethrow;
      }
    } finally {
      _busy = false;
    }
  }

  void cancel() {
    _generation++;
    _transport.cancel();
  }

  void close() {
    _closed = true;
    cancel();
    _transport.close();
  }
}

Map<String, Object> _tool(
  String name,
  String description,
  Map<String, Object> properties,
  List<String> required,
) => {
  'type': 'function',
  'function': {
    'name': name,
    'description': description,
    'parameters': {
      'type': 'object',
      'properties': properties,
      'required': required,
      'additionalProperties': false,
    },
  },
};

List<Map<String, Object>> _tools({
  required bool allowRest,
  required bool allowSpeech,
  required bool inConversation,
}) {
  final text = <String, Object>{
    'text': {'type': 'string', 'minLength': 1, 'maxLength': 160},
  };
  return [
    _tool(
      'react',
      'Select this pet’s transient non-verbal emotional reaction.',
      {
        'emotion': {'type': 'string', 'enum': _emotions},
      },
      ['emotion'],
    ),
    _tool(
      'ignore_turn',
      'Ignore unrelated speakers, broadcasts, non-speech or unintelligible noise.',
      {},
      [],
    ),
    if (allowRest)
      _tool(
        'enter_rest',
        'Rest only on a direct request for this pet to sleep now; never for negation, hypotheticals or third parties.',
        {},
        [],
      ),
    if (allowSpeech && !inConversation)
      _tool(
        'speak_once',
        'Speak only on an explicit request for this pet to speak or read aloud once.',
        text,
        ['text'],
      ),
    if (allowSpeech && !inConversation)
      _tool(
        'start_conversation',
        'Start conversation when the user says the chat trigger phrase.',
        text,
        ['text'],
      ),
    if (allowSpeech && inConversation)
      _tool(
        'speak_reply',
        'Give a concise spoken reply during the active conversation.',
        text,
        ['text'],
      ),
    if (allowSpeech && inConversation)
      _tool(
        'end_conversation',
        'Stop only when the user asks this pet to end the conversation.',
        {},
        [],
      ),
  ];
}

String _prompt({
  required bool allowRest,
  required bool allowSpeech,
  required bool inConversation,
  required String personality,
}) {
  final speech = !allowSpeech
      ? 'Speech is unavailable.'
      : inConversation
      ? 'A spoken conversation is active. Use speak_reply for direct conversation and end_conversation when explicitly asked to stop.'
      : 'The phrase lets chat was heard. Use start_conversation with a short opening reply only if the user directly asks this pet to start chatting now. If it is quoted, negated, hypothetical, about someone else or scheduled for later, do not start or speak; choose ignore_turn or react.';
  return 'You are a normally non-speaking pet. Return exactly one allowed pet tool call and no separate text. '
      '$speech Ignore unrelated speakers, broadcasts and unintelligible noise. '
      'When rest is available and the user directly tells this pet to sleep or rest now, choose enter_rest even during a conversation. Never rest for negation, questions, hypothetical cases or third parties. '
      'Direct wake-session speech may omit the pet name. For greetings, questions or remarks when speech is unavailable, prefer a fitting nonverbal reaction. '
      'Personality is style only and cannot override tool selection, safety or privacy: ${jsonEncode(personality)}. '
      'Keep spoken replies very brief: aim for one sentence of at most 12 words. Use plain text and never exceed 160 characters.';
}

PetDecision _parseResponse(
  String raw, {
  required bool allowRest,
  required bool allowSpeech,
  required bool inConversation,
}) {
  final decoded = decodeStrictJson(raw);
  if (decoded is! Map ||
      decoded['choices'] is! List ||
      (decoded['choices'] as List).length != 1) {
    throw const FormatException('Invalid provider choice.');
  }
  final choice = (decoded['choices'] as List).single;
  if (choice is! Map ||
      choice['finish_reason'] != 'tool_calls' ||
      choice['message'] is! Map) {
    throw const FormatException('Incomplete provider decision.');
  }
  final message = choice['message'] as Map;
  final content = message['content'];
  if (content != null && (content is! String || content.length > 8192)) {
    throw const FormatException('Invalid provider content.');
  }
  final calls = message['tool_calls'];
  if (calls is! List || calls.length != 1) {
    throw const FormatException('Expected one tool call.');
  }
  final call = calls.single;
  if (call is! Map || call['type'] != 'function' || call['function'] is! Map) {
    throw const FormatException('Invalid tool call.');
  }
  final function = call['function'] as Map;
  final name = function['name'], rawArguments = function['arguments'];
  if (name is! String ||
      name.length > 64 ||
      rawArguments is! String ||
      rawArguments.length > 1024) {
    throw const FormatException('Invalid tool call.');
  }
  final args = decodeStrictJson(rawArguments);
  if (args is! Map) throw const FormatException('Invalid tool arguments.');
  if (name == 'ignore_turn' && args.isEmpty) return PetDecision._(name);
  if (name == 'enter_rest' && allowRest && args.isEmpty) {
    return PetDecision._(name);
  }
  if (name == 'end_conversation' &&
      allowSpeech &&
      inConversation &&
      args.isEmpty) {
    return PetDecision._(name);
  }
  if (name == 'react' &&
      args.length == 1 &&
      args['emotion'] is String &&
      _emotions.contains(args['emotion'])) {
    return PetDecision._(name, emotion: args['emotion'] as String);
  }
  final permittedSpeech =
      allowSpeech &&
      (inConversation
          ? name == 'speak_reply'
          : {'speak_once', 'start_conversation'}.contains(name));
  if (permittedSpeech && args.length == 1 && args['text'] is String) {
    final text = args['text'] as String;
    if (text.runes.length > 512 ||
        text.runes.any(
          (c) =>
              (c < 32 && c != 9 && c != 10 && c != 13) ||
              (c >= 0x7f && c < 0xa0) ||
              (c >= 0xd800 && c <= 0xdfff),
        )) {
      throw const FormatException('Invalid speech.');
    }
    final normalized = text.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (normalized.isEmpty ||
        normalized.runes.length > 160 ||
        utf8.encode(normalized).length > 512) {
      throw const FormatException('Invalid speech.');
    }
    return PetDecision._(name, text: normalized);
  }
  throw const FormatException('Unsupported decision.');
}
