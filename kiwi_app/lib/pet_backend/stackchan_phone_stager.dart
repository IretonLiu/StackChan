import 'dart:async';
import 'dart:collection';
import 'dart:convert';

import 'package:flutter/foundation.dart';

import 'stackchan_setup_message.dart';
import 'strict_json.dart';

/// A connected StackChan configuration characteristic. The device must enforce
/// encrypted writes. No credentials are sent until the phone-setup probe works.
abstract interface class StackChanSetupChannel {
  Stream<List<int>> get notifications;
  Future<int> negotiateMtu();
  Future<void> enableNotifications();
  Future<void> writeAcknowledged(Uint8List bytes);
}

/// Stages only; it does not change the active backend or claim connectivity.
Future<void> stageStackChanPhoneBackend({
  required StackChanSetupChannel channel,
  required String host,
  required int port,
  required String token,
  required String caPem,
  required bool Function() isCurrent,
  Duration timeout = const Duration(seconds: 15),
}) async {
  if (!isCurrent()) throw StateError('Setup cancelled.');
  final payload = StackChanPhoneSetup.encode(
    host: host,
    port: port,
    token: token,
    caPem: caPem,
  );
  try {
    await _exchange(
      channel: channel,
      command: payload,
      expected: 'staged',
      isCurrent: isCurrent,
      timeout: timeout,
    );
  } finally {
    payload.fillRange(0, payload.length, 0);
  }
}

/// Explicit activation of a previously staged profile. Success acknowledges a
/// saved selection, not a verified connection. No automatic fallback exists.
Future<void> activateStackChanPhoneBackend({
  required StackChanSetupChannel channel,
  required bool Function() isCurrent,
  Duration timeout = const Duration(seconds: 15),
}) async {
  if (!isCurrent()) throw StateError('Setup cancelled.');
  final command = Uint8List.fromList(
    utf8.encode('{"cmd":"activatePhoneBackend"}'),
  );
  try {
    await _exchange(
      channel: channel,
      command: command,
      expected: 'active',
      isCurrent: isCurrent,
      timeout: timeout,
    );
  } finally {
    command.fillRange(0, command.length, 0);
  }
}

Future<void> _exchange({
  required StackChanSetupChannel channel,
  required Uint8List command,
  required String expected,
  required bool Function() isCurrent,
  required Duration timeout,
}) async {
  final probe = Uint8List.fromList(utf8.encode('{"cmd":"phoneSetupInfo"}'));
  // A FIFO with explicit waiters: a timed-out StreamIterator.moveNext()
  // leaves a pending future, so the next attempt would throw instead of
  // retrying after a slow first write.
  final waiting = Queue<Completer<String>>();
  final buffered = Queue<String>();
  void deliver(String type) {
    while (waiting.isNotEmpty) {
      final waiter = waiting.removeFirst();
      if (!waiter.isCompleted) {
        waiter.complete(type);
        return;
      }
    }
    buffered.add(type);
  }

  Future<String> nextReply() async {
    if (buffered.isNotEmpty) {
      return buffered.removeFirst();
    }
    final completer = Completer<String>();
    waiting.add(completer);
    try {
      return await completer.future.timeout(timeout);
    } finally {
      // A timed-out waiter must not swallow a later reply.
      waiting.remove(completer);
    }
  }

  var phase = 0, acceptedReplies = 0;
  final subscription = channel.notifications.listen((bytes) {
    if (bytes.length > 100 || !isCurrent()) return;
    try {
      final value = decodeStrictJson(utf8.decode(bytes));
      if (value is Map<String, dynamic> &&
          value.length == 1 &&
          value['type'] is String &&
          phase != 0 &&
          acceptedReplies < 8) {
        acceptedReplies++;
        deliver(value['type'] as String);
      }
    } on Object {
      /* ignore malformed notifications */
    }
  }, onError: (Object _) => deliver('transport_error'));

  Future<void> writeMessage(Uint8List body, int size) async {
    final frames = StackChanPhoneSetup.fragment(body, size);
    try {
      for (final frame in frames) {
        if (!isCurrent()) throw StateError('Setup cancelled.');
        await channel.writeAcknowledged(frame).timeout(timeout);
      }
    } finally {
      for (final frame in frames) {
        frame.fillRange(0, frame.length, 0);
      }
    }
  }

  Future<void> expectReply(String expected) async {
    if (!isCurrent()) throw StateError('Device did not confirm setup.');
    final reply = await nextReply();
    if (!isCurrent() || reply != expected) {
      throw StateError('Device did not confirm setup.');
    }
  }

  try {
    var mtu = 23;
    try {
      mtu = await channel.negotiateMtu().timeout(const Duration(seconds: 5));
    } on Object {
      /* use default MTU */
    }
    if (!isCurrent()) throw StateError('Setup cancelled.');
    final size = (mtu - 3).clamp(20, 247);
    await channel.enableNotifications().timeout(timeout);
    debugPrint('KIWI_SETUP: notifications on, frame size $size');
    phase = 1;
    // The device starts pairing on connect; writes are refused until the link
    // is encrypted, so retry the probe briefly instead of failing at once.
    var ready = false;
    for (var attempt = 0; attempt < 5 && !ready; attempt++) {
      if (!isCurrent()) throw StateError('Setup cancelled.');
      try {
        await writeMessage(probe, size);
        await expectReply('ready');
        debugPrint('KIWI_SETUP: probe accepted on attempt ${attempt + 1}');
        ready = true;
      } on Object {
        if (attempt == 4) rethrow;
        await Future<void>.delayed(const Duration(milliseconds: 1200));
      }
    }
    phase = 2;
    await writeMessage(command, size);
    debugPrint('KIWI_SETUP: command sent, waiting for $expected');
    await expectReply(expected);
  } finally {
    probe.fillRange(0, probe.length, 0);
    await subscription.cancel();
  }
}
