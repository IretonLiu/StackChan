import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:kiwi_companion/native/native_bluetooth_bridge.dart';
import 'package:kiwi_companion/stackchan_discovery.dart';

/// Read-only check that a provisioned Kiwi advertises the StackChan setup
/// service. It never connects, writes or sends credentials.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('Kiwi advertises the StackChan setup service', (tester) async {
    final bridge = NativeBluetoothBridge.shared;
    final found = <String, NativeBluetoothScanResult>{};
    final subscription = bridge.scanResults.listen((result) {
      if (isStackChanAdvertisement(result)) found[result.device.id] = result;
    });
    try {
      final state = await bridge.refreshAdapterState();
      expect(state, NativeBluetoothAdapterState.on);
      await bridge.startScan(withServices: const []);
      await Future<void>.delayed(const Duration(seconds: 10));
      await bridge.stopScan();
      // ignore: avoid_print
      print('BLE SETUP ADVERTISEMENTS FOUND: ${found.length}');
      expect(found, isNotEmpty);
    } finally {
      await subscription.cancel();
      try {
        await bridge.stopScan();
      } on Object {
        // Adapter already idle.
      }
    }
  }, timeout: const Timeout(Duration(minutes: 2)));
}
