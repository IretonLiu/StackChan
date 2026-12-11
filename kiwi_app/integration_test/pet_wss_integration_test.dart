import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:kiwi_companion/pet_backend/pet_wss_host.dart';
import 'package:kiwi_companion/pet_backend/tls_identity_preflight.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'Android hosts authenticated TLS presence and rejects unavailable capture',
    (tester) async {
      // These files are disposable, test-only localhost certificates pushed by
      // the test runner; no production certificate or token is used.
      const certFile = String.fromEnvironment('KIWI_TEST_CERT');
      const keyFile = String.fromEnvironment('KIWI_TEST_KEY');
      if (certFile.isEmpty || keyFile.isEmpty) {
        throw StateError(
          'Use tools/test_android_host.sh to stage test certificates.',
        );
      }
      final cert = await File(certFile).readAsBytes();
      final key = await File(keyFile).readAsBytes();
      final tls = SecurityContext()
        ..useCertificateChainBytes(cert)
        ..usePrivateKeyBytes(key);
      await verifyPhoneTlsIdentity(
        serverContext: tls,
        trustedCaPath: certFile,
        expectedHostname: '127.0.0.1',
      );
      await expectLater(
        verifyPhoneTlsIdentity(
          serverContext: tls,
          trustedCaPath: certFile,
          expectedHostname: '127.0.0.2',
        ),
        throwsFormatException,
      );
      final trust = SecurityContext(withTrustedRoots: false)
        ..setTrustedCertificatesBytes(cert);
      const token = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
      final host = await PetWssHost.start(
        address: InternetAddress.loopbackIPv4,
        port: 0,
        tls: tls,
        identity: PetIdentity(
          deviceId: 'pet-test',
          tokenSha256: sha256.convert(utf8.encode(token)).bytes,
        ),
      );
      final client = HttpClient(context: trust);
      WebSocket? ws;
      try {
        final url = 'wss://127.0.0.1:${host.port}/v1/pet';
        await expectLater(
          WebSocket.connect(url, customClient: client),
          throwsA(anything),
        );
        ws = await WebSocket.connect(
          url,
          customClient: client,
          headers: {'Authorization': 'Bearer $token'},
        );
        final messages = StreamIterator(ws);
        Future<Map<String, dynamic>> next() async {
          expect(
            await messages.moveNext().timeout(const Duration(seconds: 5)),
            isTrue,
          );
          return jsonDecode(messages.current as String) as Map<String, dynamic>;
        }

        expect((await next())['type'], 'hello.ack');
        ws.add(
          jsonEncode({
            'type': 'pet.hello',
            'fw_version': '1',
            'protocol_versions': [2],
            'caps': ['state_v1'],
          }),
        );
        expect((await next())['type'], 'hello.ready');
        expect((await next())['type'], 'state.request');
        ws.add(
          jsonEncode({'type': 'pet.state', 'version': 1, 'state': 'awake'}),
        );
        ws.add(jsonEncode({'type': 'stream.start'}));
        expect(await next(), {'type': 'session.end', 'reason': 'unavailable'});
        expect(host.petConnected, isTrue);
        expect(host.lastDeviceState, 'awake');
        ws.add(jsonEncode({'type': 'stream.stop'}));
        expect((await next())['type'], 'stream.stopped');
        await messages.cancel();
      } finally {
        await ws?.close();
        client.close(force: true);
        await host.close();
      }
    },
  );
}
