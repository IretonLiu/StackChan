import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/kiwi_api.dart';
import 'package:kiwi_companion/runtime_panel.dart';

void main() {
  test('requires an HTTPS origin with no credentials, path or query', () {
    expect(
      KiwiApi.parseOrigin('https://kiwi.example:8443').host,
      'kiwi.example',
    );
    for (final url in [
      'http://192.168.0.100:8000',
      'https://u:p@host',
      'https://host/path',
      'https://host?token=secret',
      'https://host/#fragment',
      'not a server',
    ]) {
      expect(
        () => KiwiApi.parseOrigin(url),
        throwsFormatException,
        reason: url,
      );
    }
  });

  test('invalid server is rejected without signing in', () async {
    final connection = ConnectionStateModel();
    await connection.connect('http://192.168.0.100', 'user', 'secret');
    expect(connection.signedIn, isFalse);
    expect(connection.status, isNull);
    expect(connection.error, contains('HTTPS'));
    connection.dispose();
  });

  test(
    'runtime parses only real configuration and distinguishes unknown state',
    () {
      final status = RuntimeStatus.fromJson({
        'device': {
          'connected': false,
          'last_reported_state': 'unknown',
          'received_at': null,
        },
        'asr': {'provider': 'faster_whisper', 'model': 'base.en'},
        'tts': {'provider': 'kokoro', 'enabled': true, 'voice': 'bm_lewis'},
        'llm': {'provider': 'openrouter', 'model': '@preset/test'},
        'request_activity': 'unavailable',
      });
      expect(status.connected, isFalse);
      expect(status.receivedAt, isNull);
      expect(status.asrModel, 'base.en');
      expect(status.ttsVoice, 'bm_lewis');
      expect(status.llmModel, '@preset/test');
      expect(status.requestActivity, 'unavailable');
      expect(
        () => RuntimeStatus.fromJson({'device': {}}),
        throwsFormatException,
      );
    },
  );
}
