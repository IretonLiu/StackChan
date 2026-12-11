// Superseded server-client experiment. Not used by the phone-backend app.
import 'dart:convert';
import 'dart:io';

/// A session is memory-only. TLS certificate and hostname checks use the OS trust store.
class KiwiApi {
  KiwiApi(String url) : origin = parseOrigin(url), _http = HttpClient() {
    _http.connectionTimeout = const Duration(seconds: 8);
  }
  final Uri origin;
  final HttpClient _http;
  String? _token;
  bool get authenticated => _token != null;

  static Uri parseOrigin(String value) {
    final uri = Uri.tryParse(value.trim());
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        (uri.path.isNotEmpty && uri.path != '/')) {
      throw const FormatException(
        'Enter a verified HTTPS server origin, without a path.',
      );
    }
    return uri;
  }

  Future<Object?> _request(String method, String path, {Object? body}) async {
    final request = await _http
        .openUrl(method, origin.replace(path: path))
        .timeout(const Duration(seconds: 10));
    request.followRedirects = false;
    request.headers.set(HttpHeaders.acceptHeader, 'application/json');
    if (_token != null) {
      request.headers.set(HttpHeaders.authorizationHeader, 'Bearer $_token');
    }
    if (body != null) {
      request.headers.contentType = ContentType.json;
      request.write(jsonEncode(body));
    }
    final response = await request.close().timeout(const Duration(seconds: 10));
    final bytes = <int>[];
    await for (final chunk in response.timeout(const Duration(seconds: 10))) {
      if (bytes.length + chunk.length > 65536) {
        throw const FormatException('Server response is too large.');
      }
      bytes.addAll(chunk);
    }
    if (response.statusCode == 401) {
      _token = null;
      throw const KiwiApiException('Authentication failed or expired.');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw KiwiApiException('Server returned HTTP ${response.statusCode}.');
    }
    return jsonDecode(utf8.decode(bytes));
  }

  Future<void> login(String username, String password) async {
    final result = await _request(
      'POST',
      '/v1/sessions',
      body: {'username': username, 'password': password},
    );
    if (result is! Map ||
        result['access_token'] is! String ||
        (result['access_token'] as String).isEmpty) {
      throw const FormatException('Invalid sign-in response.');
    }
    _token = result['access_token'] as String;
  }

  Future<List<PetRef>> pets() async {
    final households = await _request('GET', '/v1/households');
    if (households is! List || households.length > 32) {
      throw const FormatException('Invalid households response.');
    }
    final pets = <PetRef>[];
    for (final household in households) {
      if (household is! Map || household['household_id'] is! String) {
        throw const FormatException('Invalid household.');
      }
      final id = household['household_id'] as String;
      final devices = await _request(
        'GET',
        '/v1/households/${Uri.encodeComponent(id)}/devices',
      );
      if (devices is! List || devices.length > 128) {
        throw const FormatException('Invalid device list.');
      }
      for (final device in devices) {
        if (device is! Map ||
            device['id'] is! String ||
            device['revoked'] is! int) {
          throw const FormatException('Invalid device.');
        }
        if (device['revoked'] == 0) {
          pets.add(PetRef(id, device['id'] as String));
        }
      }
    }
    return pets;
  }

  Future<RuntimeStatus> runtime(PetRef pet) async {
    final household = Uri.encodeComponent(pet.household);
    final device = Uri.encodeComponent(pet.device);
    final value = await _request(
      'GET',
      '/v1/households/$household/devices/$device/runtime',
    );
    return RuntimeStatus.fromJson(value);
  }

  void close() {
    _token = null;
    _http.close(force: true);
  }
}

class KiwiApiException implements Exception {
  const KiwiApiException(this.message);
  final String message;
  @override
  String toString() => message;
}

class PetRef {
  const PetRef(this.household, this.device);
  final String household, device;
}

class RuntimeStatus {
  const RuntimeStatus({
    required this.connected,
    required this.state,
    required this.receivedAt,
    required this.asrProvider,
    required this.asrModel,
    required this.ttsProvider,
    required this.ttsEnabled,
    required this.ttsVoice,
    required this.llmProvider,
    required this.llmModel,
    required this.requestActivity,
  });
  final bool connected, ttsEnabled;
  final String state, asrProvider, ttsProvider, llmProvider, requestActivity;
  final String? asrModel, ttsVoice, llmModel;
  final int? receivedAt;

  factory RuntimeStatus.fromJson(Object? value) {
    if (value is! Map ||
        value['device'] is! Map ||
        value['asr'] is! Map ||
        value['tts'] is! Map ||
        value['llm'] is! Map) {
      throw const FormatException('Invalid runtime status.');
    }
    final d = value['device'] as Map,
        a = value['asr'] as Map,
        t = value['tts'] as Map,
        l = value['llm'] as Map;
    if (d['connected'] is! bool ||
        d['last_reported_state'] is! String ||
        (d['received_at'] != null && d['received_at'] is! int) ||
        a['provider'] is! String ||
        (a['model'] != null && a['model'] is! String) ||
        t['provider'] is! String ||
        t['enabled'] is! bool ||
        (t['voice'] != null && t['voice'] is! String) ||
        l['provider'] is! String ||
        (l['model'] != null && l['model'] is! String) ||
        value['request_activity'] is! String) {
      throw const FormatException('Invalid runtime status.');
    }
    return RuntimeStatus(
      connected: d['connected'] as bool,
      state: d['last_reported_state'] as String,
      receivedAt: d['received_at'] as int?,
      asrProvider: a['provider'] as String,
      asrModel: a['model'] as String?,
      ttsProvider: t['provider'] as String,
      ttsEnabled: t['enabled'] as bool,
      ttsVoice: t['voice'] as String?,
      llmProvider: l['provider'] as String,
      llmModel: l['model'] as String?,
      requestActivity: value['request_activity'] as String,
    );
  }
}
