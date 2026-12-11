import 'dart:convert';
import 'dart:typed_data';

/// Draft StackChan configuration message. Building frames does not connect,
/// write to BLE, save credentials or reconfigure a device. Values must not be
/// logged, and callers must clear buffers after use where possible.
class StackChanPhoneSetup {
  static const maxJsonBytes = 2048;
  static const maxCaBytes = 1500;
  static const headerBytes = 10;

  static Uint8List encode({
    required String host,
    required int port,
    required String token,
    required String caPem,
  }) {
    if (!_validHost(host) ||
        port < 1 ||
        port > 65535 ||
        !RegExp(r'^[A-Za-z0-9_-]{32,128}$').hasMatch(token) ||
        !_validPemShape(caPem)) {
      throw const FormatException('Invalid phone backend setup.');
    }
    final bytes = Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'cmd': 'setPhoneBackend',
          'data': {'host': host, 'port': port, 'token': token, 'ca': caPem},
        }),
      ),
    );
    if (bytes.length > maxJsonBytes) {
      throw const FormatException('Phone setup exceeds the BLE message limit.');
    }
    return bytes;
  }

  /// Original StackChan 0xaa 0x55 0xc3 v1 packet format, big-endian counters.
  /// [payloadBytes] is the negotiated GATT payload (MTU minus three).
  static List<Uint8List> fragment(Uint8List message, int payloadBytes) {
    if (message.isEmpty ||
        message.length > maxJsonBytes ||
        payloadBytes < 20 ||
        payloadBytes > 247) {
      throw const FormatException('Invalid BLE message or payload size.');
    }
    if (message.length <= payloadBytes) return [Uint8List.fromList(message)];
    final chunkSize = payloadBytes - headerBytes;
    final count = (message.length + chunkSize - 1) ~/ chunkSize;
    return List.generate(count, (index) {
      final start = index * chunkSize;
      final end = (start + chunkSize).clamp(0, message.length);
      final packet = Uint8List(headerBytes + end - start);
      packet.setRange(0, 4, [0xaa, 0x55, 0xc3, 1]);
      final header = ByteData.sublistView(packet);
      header.setUint16(4, index, Endian.big);
      header.setUint16(6, count, Endian.big);
      header.setUint16(8, message.length, Endian.big);
      packet.setRange(headerBytes, packet.length, message, start);
      return packet;
    });
  }

  static bool _validHost(String host) {
    if (host.isEmpty || host.length > 253 || host != host.toLowerCase()) {
      return false;
    }
    return host
        .split('.')
        .every(
          (label) =>
              label.length <= 63 &&
              RegExp(r'^[a-z0-9](?:[a-z0-9-]*[a-z0-9])?$').hasMatch(label),
        );
  }

  static bool _validPemShape(String ca) {
    if (utf8.encode(ca).length > maxCaBytes) return false;
    final match = RegExp(
      r'^-----BEGIN CERTIFICATE-----([A-Za-z0-9+/=\r\n]+)-----END CERTIFICATE-----[\r\n]*$',
    ).firstMatch(ca);
    return match != null &&
        match.group(1)!.replaceAll(RegExp(r'[\r\n]'), '').length >= 16;
  }
}
