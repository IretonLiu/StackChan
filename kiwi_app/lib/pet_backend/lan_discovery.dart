import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';

typedef LanNetwork = ({String address, String networkId});

/// Android NSD supplies untrusted routing information only. TLS identity and
/// bearer credentials are intentionally not accepted or returned by this API.
class LanDiscovery {
  LanDiscovery({MethodChannel? methods, EventChannel? events})
    : _methods = methods ?? const MethodChannel('kiwi/lan_discovery'),
      _events = events ?? const EventChannel('kiwi/lan_network');

  final MethodChannel _methods;
  final EventChannel _events;

  static bool isPrivateV4(String? value) {
    if (value == null) return false;
    final address = InternetAddress.tryParse(value);
    if (address == null || address.type != InternetAddressType.IPv4) {
      return false;
    }
    final bytes = address.rawAddress;
    return bytes[0] == 10 ||
        (bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31) ||
        (bytes[0] == 192 && bytes[1] == 168);
  }

  Future<String?> wifiAddress() async {
    final value = await _methods.invokeMethod<String>('wifiAddress');
    return isPrivateV4(value) ? value : null;
  }

  static LanNetwork? _parseNetwork(Object? value) {
    if (value is! Map) return null;
    final address = value['address'];
    final id = value['networkId'];
    if (address is! String ||
        !isPrivateV4(address) ||
        id is! String ||
        id.isEmpty ||
        id.length > 128) {
      return null;
    }
    return (address: address, networkId: id);
  }

  Future<LanNetwork?> wifiNetwork() async =>
      _parseNetwork(await _methods.invokeMethod<Object?>('wifiNetwork'));

  Stream<LanNetwork?> get networkChanges =>
      _events.receiveBroadcastStream().map(_parseNetwork).distinct();

  /// Register only after the WSS host has bound to [address]. The native
  /// bridge rechecks the current Wi-Fi address to catch startup races.
  Future<String> advertise({
    required LanNetwork network,
    required int port,
  }) async {
    if (!isPrivateV4(network.address) ||
        network.networkId.isEmpty ||
        port < 1 ||
        port > 65535) {
      throw ArgumentError('Expected an active private IPv4 address and port.');
    }
    final name = await _methods
        .invokeMethod<String>('advertise', {
          'address': network.address,
          'networkId': network.networkId,
          'port': port,
        })
        .timeout(const Duration(seconds: 10));
    if (name == null || name.isEmpty) {
      throw StateError('LAN advertisement failed.');
    }
    return name;
  }

  Future<void> withdraw() async => _methods.invokeMethod<void>('withdraw');
}
