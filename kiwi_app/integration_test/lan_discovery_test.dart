import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:kiwi_companion/pet_backend/lan_discovery.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('Android NSD registers and withdraws a private Wi-Fi endpoint', (
    tester,
  ) async {
    final lan = LanDiscovery();
    final address = await lan.wifiAddress();
    expect(
      address,
      isNotNull,
      reason: 'Connect the phone to private Wi-Fi first.',
    );
    // Public test endpoint: accepted connections are closed without exchanging
    // any data; no pet credentials or private audio are used by this fixture.
    final server = await ServerSocket.bind(InternetAddress(address!), 0);
    final subscription = server.listen((socket) => socket.destroy());
    try {
      final network = await lan.wifiNetwork();
      expect(network?.address, address);
      await expectLater(
        lan.advertise(
          network: (address: address, networkId: 'stale-network-id'),
          port: server.port,
        ),
        throwsA(isA<PlatformException>()),
      );
      final name = await lan.advertise(network: network!, port: server.port);
      expect(name, isNotEmpty);
      debugPrint('KIWI_NSD_TEST_READY name=$name port=${server.port}');
      await Future<void>.delayed(const Duration(seconds: 12));
      await lan.withdraw();
    } finally {
      await lan.withdraw();
      await subscription.cancel();
      await server.close();
    }
  });
}
