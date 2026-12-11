import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/stackchan_setup_message.dart';

const token = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
const ca =
    '-----BEGIN CERTIFICATE-----\nQUJDREVGR0hJSktMTU5PUA==\n-----END CERTIFICATE-----\n';

void main() {
  test('encodes the draft StackChan setup command', () {
    final bytes = StackChanPhoneSetup.encode(
      host: 'phone.kiwi.local',
      port: 8443,
      token: token,
      caPem: ca,
    );
    expect(
      utf8.decode(bytes),
      '{"cmd":"setPhoneBackend","data":{"host":"phone.kiwi.local","port":8443,"token":"$token","ca":"-----BEGIN CERTIFICATE-----\\nQUJDREVGR0hJSktMTU5PUA==\\n-----END CERTIFICATE-----\\n"}}',
    );
    expect(jsonDecode(utf8.decode(bytes)), {
      'cmd': 'setPhoneBackend',
      'data': {
        'host': 'phone.kiwi.local',
        'port': 8443,
        'token': token,
        'ca': ca,
      },
    });
  });
  test('uses the original BLE fragment header and reassembles exactly', () {
    final payload = StackChanPhoneSetup.encode(
      host: 'phone.kiwi.local',
      port: 8443,
      token: token,
      caPem: ca,
    );
    for (final mtu in [20, 97, 244]) {
      final packets = StackChanPhoneSetup.fragment(payload, mtu);
      final recovered = BytesBuilder();
      if (packets.length == 1 &&
          packets.first.length <= mtu &&
          packets.first[0] != 0xaa) {
        recovered.add(packets.first);
      } else {
        for (var index = 0; index < packets.length; index++) {
          final packet = packets[index];
          expect(packet.length, lessThanOrEqualTo(mtu));
          expect(packet.sublist(0, 4), [0xaa, 0x55, 0xc3, 1]);
          final header = ByteData.sublistView(packet);
          expect(header.getUint16(4), index);
          expect(header.getUint16(6), packets.length);
          expect(header.getUint16(8), payload.length);
          recovered.add(packet.sublist(10));
        }
      }
      expect(recovered.takeBytes(), payload);
    }
  });
  test('Dart frames are accepted by the firmware parser', () async {
    final executable =
        Platform.environment['KIWI_TEST_FIRMWARE_SETUP_DECODER']!;
    final process = await Process.start(executable, []);
    final probe = Uint8List.fromList(utf8.encode('{"cmd":"phoneSetupInfo"}'));
    final setup = StackChanPhoneSetup.encode(
      host: 'phone.kiwi.local',
      port: 8443,
      token: token,
      caPem: ca,
    );
    final activate = Uint8List.fromList(
      utf8.encode('{"cmd":"activatePhoneBackend"}'),
    );
    for (final message in [probe, setup, probe, activate]) {
      for (final frame in StackChanPhoneSetup.fragment(message, 20)) {
        process.stdin.add([frame.length >> 8, frame.length & 255]);
        process.stdin.add(frame);
      }
    }
    await process.stdin.close();
    final stdout = await process.stdout.transform(utf8.decoder).join();
    final stderr = await process.stderr.transform(utf8.decoder).join();
    expect(
      await process.exitCode.timeout(const Duration(seconds: 5)),
      0,
      reason: stderr,
    );
    expect(stdout.trim(), 'synthetic phone setup accepted');
  }, skip: Platform.environment['KIWI_TEST_FIRMWARE_SETUP_DECODER'] == null);

  test('rejects invalid bounds, endpoints, credentials and PEM shape', () {
    for (final host in [
      '',
      '-bad',
      'example..com',
      'https://phone.local',
      'UPPER.local',
    ]) {
      expect(
        () => StackChanPhoneSetup.encode(
          host: host,
          port: 8443,
          token: token,
          caPem: ca,
        ),
        throwsFormatException,
      );
    }
    expect(
      () => StackChanPhoneSetup.encode(
        host: 'phone.local',
        port: 0,
        token: token,
        caPem: ca,
      ),
      throwsFormatException,
    );
    expect(
      () => StackChanPhoneSetup.encode(
        host: 'phone.local',
        port: 8443,
        token: 'short',
        caPem: ca,
      ),
      throwsFormatException,
    );
    expect(
      () => StackChanPhoneSetup.encode(
        host: 'phone.local',
        port: 8443,
        token: token,
        caPem: 'bad',
      ),
      throwsFormatException,
    );
    expect(
      () => StackChanPhoneSetup.fragment(Uint8List(1), 19),
      throwsFormatException,
    );
    expect(
      () => StackChanPhoneSetup.fragment(Uint8List(2049), 20),
      throwsFormatException,
    );
  });
}
