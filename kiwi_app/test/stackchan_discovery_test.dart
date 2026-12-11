import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/native/native_bluetooth_bridge.dart';
import 'package:kiwi_companion/stackchan_discovery.dart';

void main() {
  NativeBluetoothScanResult result(List<String> services) =>
      NativeBluetoothScanResult(
        device: const NativeBluetoothDevice(
          remoteId: 'test',
          platformName: 'test',
          advName: 'test',
        ),
        advertisementData: {'serviceUuids': services},
        rssi: -50,
      );
  test('recognizes the original app service IDs case-insensitively', () {
    for (final id in stackChanServiceIds) {
      expect(isStackChanAdvertisement(result([id.toUpperCase()])), isTrue);
    }
    expect(
      isStackChanAdvertisement(
        result(['0000180f-0000-1000-8000-00805f9b34fb']),
      ),
      isFalse,
    );
    expect(isStackChanAdvertisement(result([])), isFalse);
  });

  test('checks the original writable and notifiable config characteristic', () {
    NativeBluetoothService service(
      NativeBluetoothCharacteristicProperties properties,
    ) => NativeBluetoothService(
      uuid: stackChanConfigService.toUpperCase(),
      characteristics: [
        NativeBluetoothCharacteristic(
          deviceId: 'test',
          serviceUuid: stackChanConfigService,
          uuid: stackChanConfigCharacteristic.toUpperCase(),
          properties: properties,
        ),
      ],
    );
    expect(
      hasOriginalSetupService([
        service(
          const NativeBluetoothCharacteristicProperties(
            write: true,
            notify: true,
          ),
        ),
      ]),
      isTrue,
    );
    expect(
      hasOriginalSetupService([
        service(const NativeBluetoothCharacteristicProperties(write: true)),
      ]),
      isFalse,
    );
    expect(
      hasOriginalSetupService([
        service(const NativeBluetoothCharacteristicProperties(notify: true)),
      ]),
      isFalse,
    );
    expect(hasOriginalSetupService([]), isFalse);
  });
}
