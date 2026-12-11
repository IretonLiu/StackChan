import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/stackchan_phone_stager.dart';

const token = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
const ca =
    '-----BEGIN CERTIFICATE-----\nQUJDREVGR0hJSktMTU5PUA==\n-----END CERTIFICATE-----\n';

class FakeChannel implements StackChanSetupChannel {
  FakeChannel({
    this.answerProbe = true,
    this.stageResponse = 'staged',
    this.mtu = 247,
  });
  final bool answerProbe;
  final String stageResponse;
  final int mtu;
  BytesBuilder fragments = BytesBuilder();
  final events = StreamController<List<int>>.broadcast(sync: true);
  final written = <List<int>>[];
  bool enabled = false;
  @override
  Stream<List<int>> get notifications => events.stream;
  @override
  Future<int> negotiateMtu() async => mtu;
  @override
  Future<void> enableNotifications() async {
    enabled = true;
  }

  @override
  Future<void> writeAcknowledged(Uint8List bytes) async {
    expect(enabled, isTrue);
    written.add(List<int>.from(bytes));
    Uint8List messageBytes = bytes;
    if (bytes[0] == 0xaa) {
      final header = ByteData.sublistView(bytes);
      final index = header.getUint16(4), count = header.getUint16(6);
      fragments.add(bytes.sublist(10));
      if (index + 1 != count) return;
      messageBytes = fragments.takeBytes();
    }
    final message =
        jsonDecode(utf8.decode(messageBytes)) as Map<String, dynamic>;
    if (message['cmd'] == 'phoneSetupInfo' && answerProbe) {
      events.add(utf8.encode('{"type":"ready"}'));
    } else if (message['cmd'] == 'setPhoneBackend') {
      events.add(utf8.encode(jsonEncode({'type': stageResponse})));
    } else if (message['cmd'] == 'activatePhoneBackend') {
      events.add(
        utf8.encode(
          jsonEncode({
            'type': stageResponse == 'staged' ? 'active' : stageResponse,
          }),
        ),
      );
    }
  }
}

void main() {
  Future<void> stage(
    FakeChannel channel, {
    Duration timeout = const Duration(seconds: 2),
    bool Function()? isCurrent,
  }) => stageStackChanPhoneBackend(
    channel: channel,
    host: 'phone.kiwi.local',
    port: 8443,
    token: token,
    caPem: ca,
    isCurrent: isCurrent ?? () => true,
    timeout: timeout,
  );

  test('requires feature probe before transmitting configuration', () async {
    final channel = FakeChannel();
    await stage(channel);
    expect(channel.written.length, 2);
    expect(
      jsonDecode(utf8.decode(channel.written[0]))['cmd'],
      'phoneSetupInfo',
    );
    expect(
      jsonDecode(utf8.decode(channel.written[1]))['cmd'],
      'setPhoneBackend',
    );
    await channel.events.close();
  });
  test('stages with the default 23-byte BLE MTU', () async {
    final channel = FakeChannel(mtu: 23);
    await stage(channel);
    expect(channel.written.length, greaterThan(2));
    expect(channel.written.every((value) => value.length <= 20), isTrue);
    await channel.events.close();
  });

  test('unsupported old firmware never receives a token', () async {
    final channel = FakeChannel(answerProbe: false);
    await expectLater(
      stage(channel, timeout: const Duration(milliseconds: 30)),
      throwsA(isA<TimeoutException>()),
    );
    // Only feature probes are retried; no configuration frame may be sent.
    expect(channel.written, isNotEmpty);
    for (final frame in channel.written) {
      final text = utf8.decode(frame);
      expect(text, isNot(contains(token)));
      expect(jsonDecode(text)['cmd'], 'phoneSetupInfo');
    }
    await channel.events.close();
  });
  test('reject response fails without claiming staging', () async {
    final channel = FakeChannel(stageResponse: 'rejected');
    await expectLater(stage(channel), throwsStateError);
    await channel.events.close();
  });
  test('activation is a separate explicit command after the probe', () async {
    final channel = FakeChannel();
    await activateStackChanPhoneBackend(
      channel: channel,
      isCurrent: () => true,
    );
    expect(channel.written.length, 2);
    expect(
      jsonDecode(utf8.decode(channel.written[0]))['cmd'],
      'phoneSetupInfo',
    );
    expect(
      jsonDecode(utf8.decode(channel.written[1]))['cmd'],
      'activatePhoneBackend',
    );
    await channel.events.close();
  });

  test('cancelled setup sends no data', () async {
    final channel = FakeChannel();
    await expectLater(stage(channel, isCurrent: () => false), throwsStateError);
    expect(channel.written, isEmpty);
    await channel.events.close();
  });
}
