import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/lan_discovery.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('kiwi/lan_discovery');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final calls = <MethodCall>[];
  setUp(() {
    calls.clear();
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      if (call.method == 'wifiAddress') return '192.168.1.23';
      if (call.method == 'wifiNetwork') {
        return {'address': '192.168.1.23', 'networkId': '42'};
      }
      if (call.method == 'advertise') return 'Kiwi-Companion';
      return null;
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('accepts only private IPv4 Wi-Fi addresses', () {
    expect(LanDiscovery.isPrivateV4('192.168.1.23'), isTrue);
    expect(LanDiscovery.isPrivateV4('172.31.2.3'), isTrue);
    expect(LanDiscovery.isPrivateV4('10.1.2.3'), isTrue);
    for (final value in [
      null,
      '127.0.0.1',
      '8.8.8.8',
      '169.254.1.1',
      '::1',
      '172.32.0.1',
      'invalid',
    ]) {
      expect(LanDiscovery.isPrivateV4(value), isFalse);
    }
  });

  test('rejects non-private or malformed Wi-Fi network identities', () async {
    final lan = LanDiscovery();
    final values = <Object?>[
      {'address': '8.8.8.8', 'networkId': '42'},
      {'address': '127.0.0.1', 'networkId': '42'},
      {'address': '192.168.1.23', 'networkId': ''},
      {'address': '192.168.1.23', 'networkId': 42},
      {'address': '192.168.1.23', 'networkId': 'x' * 129},
      null,
    ];
    for (final value in values) {
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'wifiNetwork') return value;
        return null;
      });
      expect(await lan.wifiNetwork(), isNull);
    }
  });

  test('advertisement passes endpoint only, never credentials', () async {
    final lan = LanDiscovery();
    expect(await lan.wifiAddress(), '192.168.1.23');
    final network = (address: '192.168.1.23', networkId: '42');
    expect(await lan.wifiNetwork(), network);
    expect(await lan.advertise(network: network, port: 8443), 'Kiwi-Companion');
    expect(calls.last.arguments, {
      'address': '192.168.1.23',
      'networkId': '42',
      'port': 8443,
    });
    await lan.withdraw();
    expect(calls.last.method, 'withdraw');
    await expectLater(
      lan.advertise(
        network: (address: '127.0.0.1', networkId: '42'),
        port: 8443,
      ),
      throwsArgumentError,
    );
    await expectLater(
      lan.advertise(network: network, port: 0),
      throwsArgumentError,
    );
  });
}
