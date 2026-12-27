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

/// Shared by direct requests and the phone conversation engine.
const defaultKiwiPersonality =
    'Kiwi is a small, curious robot companion. Use short, but playful robot assistance wording, but do not use "beep" or "boop" or other robotic speech patterns.';

class PetDecision {
  const PetDecision._(this.name, {this.text, this.emotion});
  factory PetDecision.speakReply(String text) {
    final normalized = text.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (normalized.isEmpty || normalized.runes.length > 4096) {
      throw ArgumentError('Invalid spoken reply.');
    }
    return PetDecision._('speak_reply', text: normalized);
  }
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

/// Optional transport capability: open an idle authenticated TLS connection
/// while the user is still speaking, so the first turn does not pay handshake
/// and connection setup latency. Prewarm is best effort and never sends text.
abstract interface class PrewarmableTransport {
  Future<void> prewarm(String apiKey);
}

class OpenRouterHttpsTransport
    implements DecisionTransport, PrewarmableTransport {
  OpenRouterHttpsTransport({this.label = ''});
  final String label;
  HttpClient? _client;
  HttpClientRequest? _request;
  int _generation = 0;
  DateTime? _lastActivity;
  bool _prewarming = false;

  bool get _connectionFresh =>
      _client != null &&
      _lastActivity != null &&
      DateTime.now().difference(_lastActivity!) < const Duration(seconds: 30);

  @override
  Future<Uint8List> post(String apiKey, Uint8List body) async {
    final generation = _generation;
    final timer = Stopwatch()..start();
    final client = _client ??= HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
        ..idleTimeout = const Duration(seconds: 60);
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
        'KIWI_TIMING: provider${label.isEmpty ? '' : '_$label'}_headers_ms=$headersMs '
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
      if (_client != null) _lastActivity = DateTime.now();
    }
  }

  @override
  Future<void> prewarm(String apiKey) async {
    if (_prewarming || _request != null || _connectionFresh) return;
    if (apiKey.isEmpty ||
        apiKey.length > 512 ||
        apiKey.contains(RegExp(r'[\x00-\x20\x7f]'))) {
      return;
    }
    _prewarming = true;
    final timer = Stopwatch()..start();
    HttpClientRequest? request;
    try {
      final client = _client ??= HttpClient()
        ..connectionTimeout = const Duration(seconds: 10)
        ..idleTimeout = const Duration(seconds: 60);
      request = await client
          .getUrl(Uri.parse('https://openrouter.ai/api/v1/key'))
          .timeout(const Duration(seconds: 5));
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $apiKey');
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      await response.drain<void>().timeout(const Duration(seconds: 5));
      _lastActivity = DateTime.now();
      debugPrint(
        'KIWI_TIMING: provider${label.isEmpty ? '' : '_$label'}_prewarm_ms='
        '${timer.elapsedMilliseconds} status=${response.statusCode}',
      );
    } on Object catch (error) {
      request?.abort();
      _client?.close(force: true);
      _client = null;
      _lastActivity = null;
      debugPrint(
        'KIWI_TIMING: provider${label.isEmpty ? '' : '_$label'}_prewarm_failed_ms='
        '${timer.elapsedMilliseconds} error=${error.runtimeType}',
      );
    } finally {
      _prewarming = false;
    }
  }

  @override
  void cancel() {
    _generation++;
    _request?.abort();
    _request = null;
    _client?.close(force: true);
    _client = null;
    _lastActivity = null;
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

// Transport/memory safety bound only; no conversational word or character
// limit is imposed on the model response.
const maxSpeechBufferCharacters = 4096;

/// Transport for the speech-only SSE stream. Kept separate from the action
/// transport so the two independent requests can run concurrently.
abstract interface class SpeechStreamTransport {
  Stream<Uint8List> postStream(String apiKey, Uint8List body);
  void cancel();
  void close();
}

class OpenRouterHttpsSpeechTransport
    implements SpeechStreamTransport, PrewarmableTransport {
  OpenRouterHttpsSpeechTransport({this.label = 'speech'});
  final String label;
  HttpClient? _client;
  HttpClientRequest? _request;
  int _generation = 0;
  DateTime? _lastActivity;
  bool _prewarming = false;

  bool get _connectionFresh =>
      _client != null &&
      _lastActivity != null &&
      DateTime.now().difference(_lastActivity!) < const Duration(seconds: 30);

  @override
  Stream<Uint8List> postStream(String apiKey, Uint8List body) async* {
    final generation = _generation;
    final timer = Stopwatch()..start();
    final client = _client ??= HttpClient()
      ..connectionTimeout = const Duration(seconds: 10)
        ..idleTimeout = const Duration(seconds: 60);
    final request = await client.postUrl(
      Uri.parse('https://openrouter.ai/api/v1/chat/completions'),
    );
    if (generation != _generation) throw const DecisionCancelled();
    _request = request;
    request.followRedirects = false;
    request.headers.contentType = ContentType.json;
    request.headers.set(HttpHeaders.acceptHeader, 'text/event-stream');
    request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $apiKey');
    request.add(body);
    try {
      final response = await request.close().timeout(
        const Duration(seconds: 20),
      );
      final headersMs = timer.elapsedMilliseconds;
      if (generation != _generation) throw const DecisionCancelled();
      if (response.statusCode != 200) {
        debugPrint(
          'KIWI_TIMING: provider_speech_headers_ms=$headersMs '
          'http_status=${response.statusCode}',
        );
        await response.drain<void>();
        throw OpenRouterException(
          'Speech provider returned HTTP ${response.statusCode}.',
        );
      }
      int? firstChunkMs, completeMs;
      var bytes = 0;
      try {
        await for (final chunk in response.timeout(
          const Duration(seconds: 20),
        )) {
          if (generation != _generation) throw const DecisionCancelled();
          if (chunk.isNotEmpty) {
            firstChunkMs ??= timer.elapsedMilliseconds;
            bytes += chunk.length;
            yield Uint8List.fromList(chunk);
          }
        }
        completeMs = timer.elapsedMilliseconds;
      } finally {
        debugPrint(
          'KIWI_TIMING: provider_speech_headers_ms=$headersMs '
          'first_chunk_ms=${firstChunkMs ?? -1} '
          'complete_ms=${completeMs ?? timer.elapsedMilliseconds} bytes=$bytes',
        );
      }
    } finally {
      if (identical(_request, request)) _request = null;
      if (_client != null) _lastActivity = DateTime.now();
    }
  }

  @override
  Future<void> prewarm(String apiKey) async {
    if (_prewarming || _request != null || _connectionFresh) return;
    if (apiKey.isEmpty ||
        apiKey.length > 512 ||
        apiKey.contains(RegExp(r'[\x00-\x20\x7f]'))) {
      return;
    }
    _prewarming = true;
    final timer = Stopwatch()..start();
    HttpClientRequest? request;
    try {
      final client = _client ??= HttpClient()
        ..connectionTimeout = const Duration(seconds: 10)
        ..idleTimeout = const Duration(seconds: 60);
      request = await client
          .getUrl(Uri.parse('https://openrouter.ai/api/v1/key'))
          .timeout(const Duration(seconds: 5));
      request.followRedirects = false;
      request.headers.set(HttpHeaders.acceptHeader, 'application/json');
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $apiKey');
      final response = await request.close().timeout(
        const Duration(seconds: 5),
      );
      await response.drain<void>().timeout(const Duration(seconds: 5));
      _lastActivity = DateTime.now();
      debugPrint(
        'KIWI_TIMING: provider_${label}_prewarm_ms='
        '${timer.elapsedMilliseconds} status=${response.statusCode}',
      );
    } on Object catch (error) {
      request?.abort();
      _client?.close(force: true);
      _client = null;
      _lastActivity = null;
      debugPrint(
        'KIWI_TIMING: provider_${label}_prewarm_failed_ms='
        '${timer.elapsedMilliseconds} error=${error.runtimeType}',
      );
    } finally {
      _prewarming = false;
    }
  }

  @override
  void cancel() {
    _generation++;
    _request?.abort();
    _request = null;
    _client?.close(force: true);
    _client = null;
    _lastActivity = null;
  }

  @override
  void close() => cancel();
}

/// Splits streamed speech at natural pauses into clauses large enough to cover
/// subsequent synthesis work. It never exposes tiny or incomplete fragments
/// to TTS. Only a memory bound applies to total response size.
class SpeechClauseExtractor {
  SpeechClauseExtractor({
    this.maxBufferCharacters = maxSpeechBufferCharacters,
    this.minClauseWords = 3,
  });
  final int maxBufferCharacters, minClauseWords;
  String _pending = '', _emitted = '';

  List<String> add(String delta) {
    if (delta.isEmpty) return const [];
    _pending += delta;
    _checkLimit();
    final clauses = <String>[];
    final boundary = RegExp(r'''[,;:—.!?…]+["')\]}]*(?=\s)''');
    while (true) {
      final matches = boundary.allMatches(_pending).toList();
      var emittedOne = false;
      for (final match in matches) {
        final clause = _normalize(_pending.substring(0, match.end));
        if (RegExp(r'\S+').allMatches(clause).length < minClauseWords) {
          continue;
        }
        _pending = _pending
            .substring(match.end)
            .replaceFirst(RegExp(r'^\s+'), '');
        _commit(clause);
        clauses.add(clause);
        emittedOne = true;
        break;
      }
      if (!emittedOne) break;
    }
    _checkLimit();
    return clauses;
  }

  List<String> finish() {
    final tail = _normalize(_pending);
    _pending = '';
    if (tail.isEmpty) return const [];
    _commit(tail);
    return [tail];
  }

  void _commit(String clause) {
    _emitted = _emitted.isEmpty ? clause : '$_emitted $clause';
    _checkLimit();
  }

  void _checkLimit() {
    final all = _normalize('$_emitted $_pending');
    if (all.length > maxBufferCharacters) {
      throw const FormatException('Speech response buffer limit exceeded.');
    }
  }

  String _normalize(String value) => normalizeSpeechText(value);
}

void validateSpeechCharacters(String value) {
  if (value.runes.any(
    (c) =>
        (c < 32 && c != 9 && c != 10 && c != 13) ||
        (c >= 0x7f && c < 0xa0) ||
        (c >= 0xd800 && c <= 0xdfff),
  )) {
    throw const FormatException('Invalid speech characters.');
  }
}

String normalizeSpeechText(String value) {
  validateSpeechCharacters(value);
  return value.trim().replaceAll(RegExp(r'\s+'), ' ');
}

/// One fully validated tool decision per final transcript. No streaming,
/// speculative speech, web search or arbitrary model/provider fallback.
class OpenRouterDecisionClient {
  OpenRouterDecisionClient({required this.preset, DecisionTransport? transport})
    : _transport = transport ?? OpenRouterHttpsTransport(label: 'action') {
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
    String personality = defaultKiwiPersonality,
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

  /// Action-only branch for parallel speech. It never returns or requests
  /// spoken text; speech is produced independently by [OpenRouterSpeechClient].
  Future<PetDecision> decideAction({
    required String apiKey,
    required String finalTranscript,
    required bool allowRest,
    required bool inConversation,
    List<ConversationMessage> history = const [],
  }) async {
    if (_closed) throw StateError('Client closed.');
    if (_busy) throw StateError('A decision is already in progress.');
    if (apiKey.isEmpty ||
        apiKey.length > 512 ||
        apiKey.contains(RegExp(r'[\x00-\x20\x7f]')) ||
        finalTranscript.trim().isEmpty ||
        finalTranscript.runes.length > 512 ||
        history.length > 8 ||
        history.any(
          (m) =>
              !{'user', 'assistant'}.contains(m.role) ||
              m.content.runes.length > 512,
        )) {
      throw ArgumentError('Invalid bounded action input.');
    }
    final generation = _generation;
    final body = {
      'model': preset,
      'messages': [
        {
          'role': 'system',
          'content':
              'You are the action controller for a small pet. The spoken reply '
              'is generated independently in parallel; do not write speech, '
              'wait for it, or return spoken text here. Return exactly one '
              'allowed action tool call and no separate text. '
              '${allowRest ? 'Use enter_rest only for a direct request for this pet to sleep now; never for negation, hypotheticals or third parties. ' : 'Entering rest is unavailable. '}'
              '${inConversation ? 'Use end_conversation only when the user explicitly asks to stop. Use react or ignore_turn for ordinary remarks.' : 'No conversation is active. Use react or ignore_turn; do not start one.'}',
        },
        ...history.map((m) => {'role': m.role, 'content': m.content}),
        {'role': 'user', 'content': finalTranscript},
      ],
      'stream': false,
      'max_tokens': 512,
      'tools': _actionTools(
        allowRest: allowRest,
        inConversation: inConversation,
      ),
      'parallel_tool_calls': false,
      'tool_choice': 'required',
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
        return _parseResponse(
          utf8.decode(response),
          allowRest: allowRest,
          allowSpeech: false,
          inConversation: inConversation,
          actionOnly: true,
        );
      } on FormatException catch (error) {
        const categories = {
          'Invalid provider choice.',
          'Incomplete provider decision.',
          'Invalid provider content.',
          'Expected one tool call.',
          'Invalid tool call.',
          'Invalid tool arguments.',
          'Unsupported decision.',
        };
        stderr.writeln(
          'KIWI_ACTION: ${categories.contains(error.message) ? error.message : 'Invalid response encoding or JSON.'}',
        );
        rethrow;
      }
    } finally {
      _busy = false;
    }
  }

  /// Best-effort connection prewarm; no transcript or speech text is sent.
  Future<void> prewarm(String apiKey) async {
    if (_closed || _busy) return;
    final transport = _transport;
    if (transport is PrewarmableTransport) {
      try {
        await (transport as PrewarmableTransport).prewarm(apiKey);
      } on Object {
        // Prewarm is optional; normal request handling reports failures.
      }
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

/// Independent speech generation. The request exposes no tools, actions or
/// action instructions, so speech cannot wait for or depend on tool results.
class OpenRouterSpeechClient {
  OpenRouterSpeechClient({
    required this.preset,
    DecisionTransport? transport,
    SpeechStreamTransport? streamTransport,
  }) : _transport = transport ?? OpenRouterHttpsTransport(label: 'speech'),
       _streamTransport =
           streamTransport ?? OpenRouterHttpsSpeechTransport(label: 'speech') {
    if (!RegExp(
      r'^(?:@preset/[A-Za-z0-9_-]{1,128}|[A-Za-z0-9._-]{1,64}/[A-Za-z0-9._:-]{1,128})$',
    ).hasMatch(preset)) {
      throw ArgumentError(
        'An operator-approved speech preset or model is required.',
      );
    }
  }
  final String preset;
  final DecisionTransport _transport;
  final SpeechStreamTransport _streamTransport;
  bool _busy = false, _closed = false;
  int _generation = 0;

  /// Stream validated, bounded speech clauses as the model emits them.
  /// TTS can begin on the first clause while the rest is still arriving.
  Stream<String> streamClauses({
    required String apiKey,
    required String finalTranscript,
    required bool inConversation,
    List<ConversationMessage> history = const [],
    String personality = defaultKiwiPersonality,
  }) async* {
    final body = _speechBody(
      apiKey: apiKey,
      finalTranscript: finalTranscript,
      inConversation: inConversation,
      history: history,
      personality: personality,
      stream: true,
    );
    final generation = _generation;
    _busy = true;
    final extractor = SpeechClauseExtractor();
    try {
      await for (final delta in _streamSpeechContent(
        apiKey,
        body,
        generation,
      )) {
        for (final clause in extractor.add(delta)) {
          yield clause;
        }
      }
      for (final clause in extractor.finish()) {
        yield clause;
      }
    } finally {
      _busy = false;
    }
  }

  /// Stream validated raw speech text deltas. The caller may wait for the
  /// complete bounded reply before starting a true streaming TTS engine; no
  /// regex or word-count clause splitting is applied here.
  Stream<String> streamText({
    required String apiKey,
    required String finalTranscript,
    required bool inConversation,
    List<ConversationMessage> history = const [],
    String personality = defaultKiwiPersonality,
  }) async* {
    final body = _speechBody(
      apiKey: apiKey,
      finalTranscript: finalTranscript,
      inConversation: inConversation,
      history: history,
      personality: personality,
      stream: true,
    );
    final generation = _generation;
    final buffer = StringBuffer();
    _busy = true;
    try {
      await for (final delta in _streamSpeechContent(
        apiKey,
        body,
        generation,
      )) {
        buffer.write(delta);
        if (buffer.length > maxSpeechBufferCharacters) {
          throw const FormatException('Speech response buffer limit exceeded.');
        }
        yield delta;
      }
      if (normalizeSpeechText(buffer.toString()).isEmpty) {
        throw const FormatException('Empty speech stream.');
      }
    } finally {
      _busy = false;
    }
  }

  Stream<String> _streamSpeechContent(
    String apiKey,
    Map<String, Object> body,
    int generation,
  ) async* {
    Object? finishReason;
    var sawData = false;
    final bytes = _streamTransport.postStream(
      apiKey,
      Uint8List.fromList(utf8.encode(jsonEncode(body))),
    );
    // Enforce the wire limit before decoding or LineSplitter can buffer an
    // arbitrarily long unterminated line. The limit includes SSE framing.
    final bounded = (() async* {
      var total = 0;
      await for (final chunk in bytes) {
        total += chunk.length;
        if (total > 256 * 1024) {
          throw const FormatException('Speech stream byte limit exceeded.');
        }
        yield chunk;
      }
    })();
    final lines = utf8.decoder.bind(bounded).transform(const LineSplitter());
    await for (final line in lines) {
      if (_closed || generation != _generation) {
        throw const DecisionCancelled();
      }
      final trimmed = line.trim();
      if (trimmed.isEmpty ||
          trimmed.startsWith(':') ||
          !trimmed.startsWith('data:')) {
        continue;
      }
      final payload = trimmed.substring(5).trim();
      if (payload == '[DONE]') break;
      sawData = true;
      final decoded = decodeStrictJson(payload);
      if (decoded is! Map) {
        throw const FormatException('Invalid speech stream event.');
      }
      if (decoded['error'] != null) {
        throw const FormatException('Speech provider stream error.');
      }
      final choices = decoded['choices'];
      if (choices is! List || choices.length != 1) {
        throw const FormatException('Invalid speech stream choice.');
      }
      final choice = choices.single;
      if (choice is! Map || choice['delta'] is! Map) {
        throw const FormatException('Invalid speech stream delta.');
      }
      final delta = choice['delta'] as Map;
      if (delta['tool_calls'] != null) {
        throw const FormatException('Unexpected tool call in speech stream.');
      }
      final content = delta['content'];
      if (content != null) {
        if (content is! String || content.length > 4096) {
          throw const FormatException('Invalid speech stream content.');
        }
        validateSpeechCharacters(content);
        if (content.isNotEmpty) yield content;
      }
      final finish = choice['finish_reason'];
      if (finish != null) {
        if (finish != 'stop') {
          throw const FormatException('Incomplete speech stream.');
        }
        finishReason = finish;
      }
    }
    if (_closed || generation != _generation) {
      throw const DecisionCancelled();
    }
    if (!sawData || finishReason != 'stop') {
      throw const FormatException('Incomplete speech stream.');
    }
  }

  Future<String> generate({
    required String apiKey,
    required String finalTranscript,
    required bool inConversation,
    List<ConversationMessage> history = const [],
    String personality = defaultKiwiPersonality,
  }) async {
    final generation = _generation;
    final body = _speechBody(
      apiKey: apiKey,
      finalTranscript: finalTranscript,
      inConversation: inConversation,
      history: history,
      personality: personality,
      stream: false,
    );
    _busy = true;
    try {
      final response = await _transport.post(
        apiKey,
        Uint8List.fromList(utf8.encode(jsonEncode(body))),
      );
      if (_closed || generation != _generation) throw const DecisionCancelled();
      if (response.length > 16384) {
        throw const FormatException('Speech provider response too large.');
      }
      return _parseSpeechResponse(utf8.decode(response));
    } finally {
      _busy = false;
    }
  }

  Map<String, Object> _speechBody({
    required String apiKey,
    required String finalTranscript,
    required bool inConversation,
    required List<ConversationMessage> history,
    required String personality,
    required bool stream,
  }) {
    if (_closed) throw StateError('Client closed.');
    if (_busy) throw StateError('A speech request is already in progress.');
    if (apiKey.isEmpty ||
        apiKey.length > 512 ||
        apiKey.contains(RegExp(r'[\x00-\x20\x7f]')) ||
        finalTranscript.trim().isEmpty ||
        finalTranscript.runes.length > 512 ||
        personality.runes.length > 512 ||
        history.length > 8 ||
        (!inConversation && history.isNotEmpty) ||
        history.any(
          (m) =>
              !{'user', 'assistant'}.contains(m.role) ||
              m.content.runes.length > 512,
        )) {
      throw ArgumentError('Invalid bounded speech input.');
    }
    return {
      'model': preset,
      'messages': [
        {
          'role': 'system',
          'content':
              'You are the speaking voice of Kiwi. Return only the next short '
              'spoken reply as plain text, with no tool calls, JSON, actions or '
              'stage directions. Never decide whether to sleep, stop or use '
              'tools. Use natural punctuation and commas so the reply can be '
              'split into clauses while speaking. '
              'Personality is style only: ${jsonEncode(personality)}.',
        },
        ...history.map((m) => {'role': m.role, 'content': m.content}),
        {'role': 'user', 'content': finalTranscript},
      ],
      'stream': stream,
      'max_tokens': 512,
      'provider': {'data_collection': 'deny', 'zdr': true},
    };
  }

  /// Best-effort connection prewarm for the streaming speech transport.
  Future<void> prewarm(String apiKey) async {
    if (_closed || _busy) return;
    final streamTransport = _streamTransport;
    if (streamTransport is PrewarmableTransport) {
      try {
        await (streamTransport as PrewarmableTransport).prewarm(apiKey);
      } on Object {
        // Prewarm is optional; normal request handling reports failures.
      }
    }
  }

  void cancel() {
    _generation++;
    _transport.cancel();
    _streamTransport.cancel();
  }

  void close() {
    _closed = true;
    cancel();
    _transport.close();
    _streamTransport.close();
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

List<Map<String, Object>> _actionTools({
  required bool allowRest,
  required bool inConversation,
}) => [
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
  if (inConversation)
    _tool(
      'end_conversation',
      'Stop only when the user explicitly asks this pet to end the conversation.',
      {},
      [],
    ),
];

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
  bool actionOnly = false,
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
      (actionOnly || allowSpeech) &&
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
  if (actionOnly) throw const FormatException('Unsupported decision.');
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

String _parseSpeechResponse(String raw) {
  final decoded = decodeStrictJson(raw);
  if (decoded is! Map ||
      decoded['choices'] is! List ||
      (decoded['choices'] as List).length != 1) {
    throw const FormatException('Invalid speech response choice.');
  }
  final choice = (decoded['choices'] as List).single;
  if (choice is! Map ||
      choice['finish_reason'] != 'stop' ||
      choice['message'] is! Map) {
    throw const FormatException('Incomplete speech response.');
  }
  final message = choice['message'] as Map;
  final content = message['content'];
  if (content is! String || content.length > 4096) {
    throw const FormatException('Invalid speech response content.');
  }
  if (message['tool_calls'] != null) {
    throw const FormatException('Unexpected tool call in speech response.');
  }
  if (content.runes.any(
    (c) =>
        (c < 32 && c != 9 && c != 10 && c != 13) ||
        (c >= 0x7f && c < 0xa0) ||
        (c >= 0xd800 && c <= 0xdfff),
  )) {
    throw const FormatException('Invalid speech response characters.');
  }
  final text = content.trim().replaceAll(RegExp(r'\s+'), ' ');
  if (text.isEmpty || text.runes.length > maxSpeechBufferCharacters) {
    throw const FormatException('Speech response is empty or too large.');
  }
  return text;
}
