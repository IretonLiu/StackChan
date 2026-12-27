import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/pet_wss_host.dart';

void main() {
  test('new authenticated session clears the previous session state until a new report', () async {
    final dir = await Directory.systemTemp.createTemp('kiwi-state-test-');
    final cert = '${dir.path}/cert.pem', key = '${dir.path}/key.pem';
    final command = await Process.run('openssl', [
      'req',
      '-x509',
      '-newkey',
      'rsa:2048',
      '-nodes',
      '-keyout',
      key,
      '-out',
      cert,
      '-days',
      '1',
      '-subj',
      '/CN=127.0.0.1',
      '-addext',
      'subjectAltName=IP:127.0.0.1',
    ]);
    expect(command.exitCode, 0);
    const token = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
    final host = await PetWssHost.start(
      address: InternetAddress.loopbackIPv4,
      port: 0,
      tls: SecurityContext()
        ..useCertificateChain(cert)
        ..usePrivateKey(key),
      identity: PetIdentity(
        deviceId: 'pet-test',
        tokenSha256: sha256.convert(utf8.encode(token)).bytes,
      ),
    );
    final client = HttpClient(
      context: SecurityContext(withTrustedRoots: false)
        ..setTrustedCertificates(cert),
    );
    WebSocket? socket;
    try {
      Future<(WebSocket, StreamIterator<dynamic>)> connect() async {
        final ws = await WebSocket.connect(
          'wss://127.0.0.1:${host.port}/v1/pet',
          customClient: client,
          headers: {'Authorization': 'Bearer $token'},
        );
        final it = StreamIterator<dynamic>(ws);
        expect(await it.moveNext().timeout(const Duration(seconds: 3)), isTrue);
        ws.add(
          jsonEncode({
            'type': 'pet.hello',
            'fw_version': '1.0',
            'protocol_versions': [2],
            'caps': ['state_v1'],
          }),
        );
        expect(await it.moveNext().timeout(const Duration(seconds: 3)), isTrue);
        expect(jsonDecode(it.current as String)['type'], 'hello.ready');
        expect(await it.moveNext().timeout(const Duration(seconds: 3)), isTrue);
        expect(jsonDecode(it.current as String)['type'], 'state.request');
        return (ws, it);
      }

      final first = await connect();
      socket = first.$1;
      socket.add(
        jsonEncode({'type': 'pet.state', 'version': 1, 'state': 'sleeping'}),
      );
      socket.add(jsonEncode({'type': 'ping'}));
      expect(
        await first.$2.moveNext().timeout(const Duration(seconds: 3)),
        isTrue,
      );
      expect(jsonDecode(first.$2.current as String)['type'], 'pong');
      expect(host.lastDeviceState, 'sleeping');
      expect(host.stateReceivedAt, isNotNull);
      await socket.close();
      await first.$2.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(host.petConnected, isFalse);
      expect(host.lastDeviceState, 'sleeping'); // Only a last-known report.
      final second = await connect();
      socket = second.$1;
      expect(host.petConnected, isTrue);
      expect(host.lastDeviceState, 'unknown');
      expect(host.stateReceivedAt, isNull);
      socket.add(
        jsonEncode({'type': 'pet.state', 'version': 1, 'state': 'awake'}),
      );
      socket.add(jsonEncode({'type': 'ping'}));
      expect(
        await second.$2.moveNext().timeout(const Duration(seconds: 3)),
        isTrue,
      );
      expect(jsonDecode(second.$2.current as String)['type'], 'pong');
      expect(host.lastDeviceState, 'awake');
      expect(host.stateReceivedAt, isNotNull);
      await socket.close();
      await second.$2.cancel();
    } finally {
      await socket?.close();
      client.close(force: true);
      await host.close();
      await dir.delete(recursive: true);
    }
  });
}
