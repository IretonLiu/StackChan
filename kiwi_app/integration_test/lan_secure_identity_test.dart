import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:kiwi_companion/pet_backend/lan_discovery.dart';
import 'package:kiwi_companion/pet_backend/pet_wss_host.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const cert = String.fromEnvironment('KIWI_TEST_CERT');
  const key = String.fromEnvironment('KIWI_TEST_KEY');
  const token =
      'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'; // Public test credential.
  testWidgets('Wi-Fi WSS endpoint can be advertised with a DNS TLS identity', (
    tester,
  ) async {
    final lan = LanDiscovery();
    final network = await lan.wifiNetwork();
    expect(
      network,
      isNotNull,
      reason: 'Connect the phone to private Wi-Fi first.',
    );
    final host = await PetWssHost.start(
      address: InternetAddress(network!.address),
      port: 0,
      tls: SecurityContext()
        ..useCertificateChain(cert)
        ..usePrivateKey(key),
      identity: PetIdentity(
        deviceId: 'fixture-pet',
        tokenSha256: sha256.convert(utf8.encode(token)).bytes,
      ),
    );
    try {
      final name = await lan.advertise(network: network, port: host.port);
      debugPrint('KIWI_SECURE_NSD_READY name=$name port=${host.port}');
      await Future<void>.delayed(const Duration(seconds: 15));
    } finally {
      await lan.withdraw();
      await host.close();
    }
  }, skip: cert.isEmpty || key.isEmpty);
}
