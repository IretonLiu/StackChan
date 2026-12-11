import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:permission_handler/permission_handler.dart';

import 'native/native_bluetooth_bridge.dart';
import 'pet_backend/backend_service.dart';
import 'pet_backend/stackchan_phone_stager.dart';

// The same advertised service IDs used by the original StackChan app.
const stackChanConfigService = 'e2e5e5ff-1234-5678-1234-56789abcdef0';
const stackChanConfigCharacteristic = 'e2e5e5e3-1234-5678-1234-56789abcdef0';
const stackChanServiceIds = {
  'e2e5e5ff-1234-5678-1234-56789abcdef0',
  'e2e5e5e0-1234-5678-1234-56789abcdef0',
};

bool isStackChanAdvertisement(NativeBluetoothScanResult result) {
  final advertised = result.advertisementData['serviceUuids'];
  return advertised is List &&
      advertised.any(
        (value) => stackChanServiceIds.contains(value.toString().toLowerCase()),
      );
}

bool hasOriginalSetupService(List<NativeBluetoothService> services) => services
    .where((service) => service.uuid.toLowerCase() == stackChanConfigService)
    .any(
      (service) => service.characteristics.any(
        (characteristic) =>
            characteristic.uuid.toLowerCase() ==
                stackChanConfigCharacteristic &&
            characteristic.properties.canWrite &&
            (characteristic.properties.notify ||
                characteristic.properties.indicate),
      ),
    );

/// Discovery and read-only service inspection. Kiwi's current pet firmware
/// does not expose this BLE setup service; this does not authenticate a pet.
class StackChanDiscovery extends StatefulWidget {
  const StackChanDiscovery({super.key, this.settings});
  final BackendSettings? settings;
  @override
  State<StackChanDiscovery> createState() => _StackChanDiscoveryState();
}

class _StackChanDiscoveryState extends State<StackChanDiscovery>
    with WidgetsBindingObserver {
  final found = <String, NativeBluetoothScanResult>{};
  final setupDevices = <String>{};
  final stagedDevices = <String, BackendSettings>{};
  StreamSubscription<NativeBluetoothScanResult>? _results;
  StreamSubscription<int>? _errors;
  Timer? _timer;
  bool _scanning = false, _starting = false, _checking = false;
  NativeBluetoothDevice? _checkingDevice;
  int _generation = 0;
  String? _message;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  Future<void> _scan() async {
    if (_starting || _scanning || _checking) return;
    if (!Platform.isAndroid) {
      setState(
        () => _message = 'Bluetooth discovery is available on Android only.',
      );
      return;
    }
    final generation = ++_generation;
    setState(() {
      _starting = true;
      _message = null;
      found.clear();
      setupDevices.clear();
    });
    final bridge = NativeBluetoothBridge.shared;
    try {
      final api = await bridge.androidApiLevel();
      if (!mounted || generation != _generation) return;
      final permissions = api >= 31
          ? [Permission.bluetoothScan, Permission.bluetoothConnect]
          : [Permission.locationWhenInUse];
      final statuses = await permissions.request();
      if (!mounted || generation != _generation) return;
      if (statuses.values.any((status) => !status.isGranted)) {
        setState(
          () => _message = 'Bluetooth permission is needed to find StackChan.',
        );
        return;
      }
      final state = await bridge.refreshAdapterState();
      if (!mounted || generation != _generation) return;
      if (state != NativeBluetoothAdapterState.on) {
        setState(() => _message = 'Turn on Bluetooth, then try again.');
        return;
      }
      _results = bridge.scanResults.listen((result) {
        if (!mounted ||
            generation != _generation ||
            !isStackChanAdvertisement(result)) {
          return;
        }
        if (result.device.id.isEmpty ||
            (!found.containsKey(result.device.id) && found.length >= 20)) {
          return;
        }
        setState(() => found[result.device.id] = result);
      });
      _errors = bridge.scanErrors.listen((_) {
        if (!mounted || generation != _generation) return;
        setState(() => _message = 'Bluetooth scan failed. Try again.');
        unawaited(_stop());
      });
      // Match the original Android app: scan broadly, then filter advertised
      // service UUIDs in the app. Some Android devices miss filtered adverts.
      await bridge.startScan(withServices: const []);
      if (!mounted || generation != _generation) {
        await bridge.stopScan();
        return;
      }
      setState(() {
        _scanning = true;
      });
      _timer = Timer(const Duration(seconds: 12), () {
        if (mounted && found.isEmpty) {
          setState(
            () => _message = 'No StackChan Bluetooth setup service found.',
          );
        }
        unawaited(_stop());
      });
    } on Object {
      if (mounted && generation == _generation) {
        setState(() => _message = 'Could not start Bluetooth discovery.');
      }
      await _stop();
    } finally {
      if (mounted && generation == _generation) {
        setState(() => _starting = false);
      }
    }
  }

  Future<void> _stop() async {
    _generation++;
    _timer?.cancel();
    _timer = null;
    await _results?.cancel();
    _results = null;
    await _errors?.cancel();
    _errors = null;
    if (_scanning || _starting) {
      try {
        await NativeBluetoothBridge.shared.stopScan();
      } on Object {
        /* already disconnected */
      }
    }
    if (mounted) {
      setState(() {
        _starting = false;
        _scanning = false;
      });
    }
  }

  Future<void> _check(NativeBluetoothDevice device) async {
    if (_checking) return;
    setState(() => _checking = true);
    await _stop();
    if (!mounted) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) {
      setState(() => _checking = false);
      return;
    }
    final generation = ++_generation;
    setState(() {
      _checkingDevice = device;
      _message = null;
    });
    try {
      debugPrint('KIWI_SETUP: connecting');
      await device.connect(timeout: const Duration(seconds: 15));
      debugPrint('KIWI_SETUP: connected');
      if (!mounted || generation != _generation) return;
      final services = await device.discoverServices(timeout: 15);
      if (!mounted || generation != _generation) return;
      final supported = hasOriginalSetupService(services);
      setState(() {
        if (supported) setupDevices.add(device.id);
        _message = supported
            ? (widget.settings == null
                  ? 'Setup service found. Start the phone test backend to stage settings.'
                  : 'Setup service found. You can stage the phone test settings.')
            : 'This device does not expose the original StackChan setup service.';
      });
    } on Object {
      if (mounted && generation == _generation) {
        setState(
          () => _message =
              'Could not inspect the Bluetooth setup service. Try again.',
        );
      }
    } finally {
      try {
        await device.disconnect().timeout(const Duration(seconds: 3));
      } on Object {
        /* already disconnected */
      }
      if (identical(_checkingDevice, device)) {
        _checkingDevice = null;
        if (mounted) setState(() => _checking = false);
      }
    }
  }

  Future<void> _stage(NativeBluetoothDevice device) async {
    final settings = widget.settings;
    if (_checking || settings == null) return;
    final approved = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Stage phone setup?'),
        content: const Text(
          'This sends the test phone address, CA and device token over Bluetooth. It stages settings only; Kiwi will not switch backends.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('CANCEL'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('STAGE TEST SETUP'),
          ),
        ],
      ),
    );
    if (!mounted || approved != true || !identical(widget.settings, settings)) {
      return;
    }
    setState(() {
      _checking = true;
      _message = null;
    });
    await _stop();
    if (!mounted) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) {
      setState(() => _checking = false);
      return;
    }
    final generation = ++_generation;
    _checkingDevice = device;
    try {
      final caFile = File(settings.trustedCaPath);
      if (await caFile.length() > 1500) {
        throw const FormatException('CA is too large.');
      }
      final ca = await caFile.readAsString();
      // Like the original StackChan app, this flow does not pair: the config
      // characteristic is unprotected and the phone authorises the write at
      // the application layer. The pet's WSS link keeps TLS + token auth.
      await device.connect(timeout: const Duration(seconds: 15));
      debugPrint('KIWI_SETUP: connected');
      final current = await device.discoverServices(timeout: 15);
      final active = current.firstWhere(
        (item) => item.uuid.toLowerCase() == stackChanConfigService,
      );
      final writable = active.characteristics.firstWhere(
        (item) => item.uuid.toLowerCase() == stackChanConfigCharacteristic,
      );
      await stageStackChanPhoneBackend(
        channel: _OriginalSetupChannel(device, writable),
        host: settings.serverHostname,
        port: settings.port,
        token: settings.petToken,
        caPem: ca,
        isCurrent: () =>
            mounted &&
            generation == _generation &&
            identical(widget.settings, settings),
      );
      debugPrint('KIWI_SETUP: staged');
      if (mounted && generation == _generation) {
        setState(() {
          stagedDevices[device.id] = settings;
          _message = 'Test settings staged. Kiwi has not switched backends.';
        });
      }
    } on Object catch (error) {
      debugPrint('KIWI_SETUP: failed $error');
      if (mounted && generation == _generation) {
        setState(
          () => _message = 'Could not confirm staging. Check pairing, CA and firmware support.',
        );
      }
    } finally {
      try {
        await device.disconnect().timeout(const Duration(seconds: 3));
      } on Object {
        /* already disconnected */
      }
      if (identical(_checkingDevice, device)) {
        _checkingDevice = null;
        if (mounted) setState(() => _checking = false);
      }
    }
  }

  Future<void> _activate(NativeBluetoothDevice device) async {
    final settings = widget.settings;
    if (_checking ||
        settings == null ||
        !identical(stagedDevices[device.id], settings)) {
      return;
    }
    final approved = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('Switch to phone backend?'),
        content: const Text(
          'Kiwi will use the staged phone settings. If the phone is unavailable, Kiwi will stay offline rather than automatically returning to the old server.',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('CANCEL'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('SWITCH TEST DEVICE'),
          ),
        ],
      ),
    );
    if (!mounted || approved != true || !identical(widget.settings, settings)) {
      return;
    }
    setState(() {
      _checking = true;
      _message = null;
    });
    await _stop();
    if (!mounted) return;
    final lifecycle = WidgetsBinding.instance.lifecycleState;
    if (lifecycle != null && lifecycle != AppLifecycleState.resumed) {
      setState(() => _checking = false);
      return;
    }
    final generation = ++_generation;
    _checkingDevice = device;
    try {
      await device.connect(timeout: const Duration(seconds: 15));
      if (!mounted ||
          generation != _generation ||
          !identical(widget.settings, settings)) {
        return;
      }
      final services = await device.discoverServices(timeout: 15);
      final service = services.firstWhere(
        (item) => item.uuid.toLowerCase() == stackChanConfigService,
      );
      final characteristic = service.characteristics.firstWhere(
        (item) => item.uuid.toLowerCase() == stackChanConfigCharacteristic,
      );
      if (!characteristic.properties.write ||
          !(characteristic.properties.notify ||
              characteristic.properties.indicate)) {
        throw StateError('Setup characteristic unavailable.');
      }
      await activateStackChanPhoneBackend(
        channel: _OriginalSetupChannel(device, characteristic),
        isCurrent: () =>
            mounted &&
            generation == _generation &&
            identical(widget.settings, settings),
      );
      if (mounted && generation == _generation) {
        setState(
          () =>
              _message = 'Phone profile selected. Waiting for Kiwi to connect.',
        );
      }
    } on Object {
      if (mounted && generation == _generation) {
        setState(
          () => _message = 'Could not confirm selection. Check Kiwi’s connection status before retrying.',
        );
      }
    } finally {
      try {
        await device.disconnect().timeout(const Duration(seconds: 3));
      } on Object {
        /* already disconnected */
      }
      if (identical(_checkingDevice, device)) {
        _checkingDevice = null;
        if (mounted) setState(() => _checking = false);
      }
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.hidden ||
        state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached) {
      unawaited(_stop());
      final device = _checkingDevice;
      if (device != null) {
        unawaited(device.disconnect().catchError((Object _) {}));
      }
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_stop());
    final device = _checkingDevice;
    if (device != null) {
      unawaited(device.disconnect().catchError((Object _) {}));
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      OutlinedButton(
        onPressed: _starting || _checking
            ? null
            : _scanning
            ? () => unawaited(_stop())
            : () => unawaited(_scan()),
        child: Text(
          _checking
              ? 'CHECKING DEVICE…'
              : _starting
              ? 'STARTING BLUETOOTH…'
              : _scanning
              ? 'STOP SCAN'
              : 'FIND STACKCHAN',
        ),
      ),
      if (_message != null)
        Text(
          _message!,
          style: const TextStyle(fontSize: 12, color: Colors.orangeAccent),
        ),
      if (!_scanning && found.isEmpty && _message == null)
        const Text(
          'Discovery uses the original StackChan Bluetooth service.',
          style: TextStyle(fontSize: 12, color: Colors.grey),
        ),
      for (final result in found.values)
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: Text(
            result.device.advName.isEmpty ? 'StackChan' : result.device.advName,
          ),
          subtitle: Text(
            setupDevices.contains(result.device.id)
                ? 'Setup service found.'
                : 'Tap to check its setup service.',
          ),
          trailing:
              setupDevices.contains(result.device.id) && widget.settings != null
              ? TextButton(
                  onPressed: _checking
                      ? null
                      : identical(
                          stagedDevices[result.device.id],
                          widget.settings,
                        )
                      ? () => unawaited(_activate(result.device))
                      : () => unawaited(_stage(result.device)),
                  child: Text(
                    identical(stagedDevices[result.device.id], widget.settings)
                        ? 'ACTIVATE'
                        : 'STAGE',
                  ),
                )
              : null,
          onTap: _checking ? null : () => unawaited(_check(result.device)),
        ),
      const Text(
        'Current Kiwi firmware does not yet support phone setup over Bluetooth.',
        style: TextStyle(fontSize: 12, color: Colors.grey),
      ),
    ],
  );
}

class _OriginalSetupChannel implements StackChanSetupChannel {
  _OriginalSetupChannel(this.device, this.characteristic);
  final NativeBluetoothDevice device;
  final NativeBluetoothCharacteristic characteristic;
  @override
  Stream<List<int>> get notifications => characteristic.lastValueStream;
  @override
  Future<int> negotiateMtu() => device.requestMtu(247);
  @override
  Future<void> enableNotifications() async {
    if (!await characteristic.setNotifyValue(true)) {
      throw StateError('Cannot enable device notifications.');
    }
  }

  @override
  Future<void> writeAcknowledged(Uint8List bytes) =>
      characteristic.write(bytes, withoutResponse: false);
}
