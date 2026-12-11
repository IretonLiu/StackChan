import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:kiwi_companion/pet_backend/pet_wss_host.dart';
import 'package:kiwi_companion/pet_backend/tls_identity_preflight.dart';

/// On-device check that the staged phone identity actually serves TLS on the
/// configured private address and that the host accepts a matching token.
/// Uses only the synthetic test profile already provisioned on this phone.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('phone identity serves verified TLS on the LAN address', (
    tester,
  ) async {
    const certFile = String.fromEnvironment('KIWI_PHONE_CERT');
    const keyFile = String.fromEnvironment('KIWI_PHONE_KEY');
    const host = String.fromEnvironment('KIWI_PHONE_HOST');
    const port = int.fromEnvironment('KIWI_PHONE_PORT', defaultValue: 8443);
    const token = String.fromEnvironment('KIWI_PHONE_TOKEN');
    if (certFile.isEmpty || keyFile.isEmpty || host.isEmpty || token.isEmpty) {
      throw StateError('Run tools/test_phone_identity.sh.');
    }
    final cert = await File(certFile).readAsBytes();
    final key = await File(keyFile).readAsBytes();
    final tls = SecurityContext()
      ..useCertificateChainBytes(cert)
      ..usePrivateKeyBytes(key);

    await verifyPhoneTlsIdentity(
      serverContext: tls,
      trustedCaPath: certFile,
      expectedHostname: host,
    );

    final address = InternetAddress(host);
    final identity = PetIdentity(
      deviceId: 'pet-test',
      tokenSha256: sha256.convert(utf8.encode(token)).bytes,
    );
    final pet = await PetWssHost.start(
      address: address,
      port: port,
      tls: tls,
      identity: identity,
    );
    final client = HttpClient(
      context: SecurityContext(withTrustedRoots: false)
        ..setTrustedCertificates(certFile),
    );
    WebSocket? socket;
    try {
      expect(pet.port, port);
      final url = 'wss://$host:$port/v1/pet';
      // Probe only: record whether an unauthenticated upgrade is refused.
      var unauthenticatedAccepted = false;
      try {
        final probe = await WebSocket.connect(url, customClient: client);
        unauthenticatedAccepted = true;
        await probe.close();
      } on Object {
        unauthenticatedAccepted = false;
      }
      socket = await WebSocket.connect(
        url,
        customClient: client,
        headers: {'Authorization': 'Bearer $token'},
      );
      final messages = StreamIterator(socket);
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 5)),
        isTrue,
      );
      expect(
        jsonDecode(messages.current as String),
        containsPair('type', 'hello.ack'),
      );
      expect(pet.petConnected, isFalse); // presence begins after pet.hello
      await messages.cancel();
      // Public test profile only; no credentials are printed.
      // ignore: avoid_print
      print(
        'PHONE IDENTITY OK host=$host port=$port '
        'unauthenticated_upgrade=$unauthenticatedAccepted',
      );
    } finally {
      await socket?.close();
      client.close(force: true);
      await pet.close();
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
