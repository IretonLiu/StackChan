import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/pet_wss_host.dart';
import 'package:kiwi_companion/pet_backend/speech_delivery.dart';
import 'package:kiwi_companion/pet_backend/openrouter.dart';

import 'phone_turn_engine_test.dart' show FakeTransport, response;

import 'package:kiwi_companion/pet_backend/turn_engine.dart';

void main() {
  late Directory temporary;
  late String certPath;
  late String keyPath;
  const token = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'; // Test-only.
  PetIdentity identity() => PetIdentity(
    deviceId: 'pet-test',
    tokenSha256: sha256.convert(utf8.encode(token)).bytes,
  );
  SecurityContext serverTls() => SecurityContext()
    ..useCertificateChain(certPath)
    ..usePrivateKey(keyPath);
  HttpClient trustedClient() => HttpClient(
    context: SecurityContext(withTrustedRoots: false)
      ..setTrustedCertificates(certPath),
  );

  setUpAll(() async {
    temporary = await Directory.systemTemp.createTemp('kiwi-wss-test-');
    certPath = '${temporary.path}/cert.pem';
    keyPath = '${temporary.path}/key.pem';
    final result = await Process.run('openssl', [
      'req',
      '-x509',
      '-newkey',
      'rsa:2048',
      '-nodes',
      '-keyout',
      keyPath,
      '-out',
      certPath,
      '-days',
      '1',
      '-subj',
      '/CN=127.0.0.1',
      '-addext',
      'subjectAltName=IP:127.0.0.1',
    ]);
    if (result.exitCode != 0) {
      throw StateError('Could not generate temporary test certificate');
    }
  });

  tearDownAll(() async {
    await temporary.delete(recursive: true);
  });

  test('UI expression uses authenticated capability and correlates acknowledgement', () async {
    final host = await PetWssHost.start(
      address: InternetAddress.loopbackIPv4,
      port: 0,
      tls: serverTls(),
      identity: identity(),
    );
    final client = trustedClient();
    WebSocket? socket;
    try {
      expect(await host.requestExpression('happy'), 'unavailable');
      socket = await WebSocket.connect(
        'wss://127.0.0.1:${host.port}/v1/pet',
        customClient: client,
        headers: {'Authorization': 'Bearer $token'},
      );
      final messages = StreamIterator(socket);
      Future<Map<String, dynamic>> next() async {
        expect(
          await messages.moveNext().timeout(const Duration(seconds: 3)),
          isTrue,
        );
        return jsonDecode(messages.current as String) as Map<String, dynamic>;
      }

      expect((await next())['type'], 'hello.ack');
      socket.add(
        jsonEncode({
          'type': 'pet.hello',
          'fw_version': '1.0',
          'protocol_versions': [2],
          'caps': ['express'],
        }),
      );
      expect((await next())['type'], 'hello.ready');
      expect(host.supportsExpressions, isTrue);
      expect(await host.requestExpression('angry'), 'unsupported');
      final pending = host.requestExpression('happy');
      final intent = await next();
      expect(intent['type'], 'pet.intent');
      expect(intent['expression'], {'name': 'happy', 'duration_ms': 2000});
      expect(await host.requestExpression('happy'), 'busy');
      socket.add(
        jsonEncode({
          'type': 'pet.intent_result',
          'version': 2,
          'id': intent['id'],
          'status': 'started',
        }),
      );
      expect(await pending, 'started');
      expect(host.petConnected, isTrue);
    } finally {
      await socket?.close();
      client.close(force: true);
      await host.close();
    }
  });

  test(
    'UI expression is unavailable on disconnect and gated by capability',
    () async {
      final host = await PetWssHost.start(
        address: InternetAddress.loopbackIPv4,
        port: 0,
        tls: serverTls(),
        identity: identity(),
      );
      final client = trustedClient();
      WebSocket? socket;
      try {
        socket = await WebSocket.connect(
          'wss://127.0.0.1:${host.port}/v1/pet',
          customClient: client,
          headers: {'Authorization': 'Bearer $token'},
        );
        final messages = StreamIterator(socket);
        Future<Map<String, dynamic>> next() async {
          expect(
            await messages.moveNext().timeout(const Duration(seconds: 3)),
            isTrue,
          );
          return jsonDecode(messages.current as String) as Map<String, dynamic>;
        }

        await next();
        socket.add(
          jsonEncode({
            'type': 'pet.hello',
            'fw_version': '1.0',
            'protocol_versions': [2],
            'caps': <String>[],
          }),
        );
        expect((await next())['type'], 'hello.ready');
        expect(host.supportsExpressions, isFalse);
        expect(await host.requestExpression('happy'), 'unsupported');
        await socket.close();
        for (var i = 0; i < 100 && host.petConnected; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(await host.requestExpression('happy'), 'unavailable');
      } finally {
        await socket?.close();
        client.close(force: true);
        await host.close();
      }
    },
  );

  test(
    'rejects wildcard bind, untrusted TLS and unauthenticated clients',
    () async {
      await expectLater(
        PetWssHost.start(
          address: InternetAddress.anyIPv4,
          port: 0,
          tls: serverTls(),
          identity: identity(),
        ),
        throwsArgumentError,
      );
      for (final invalid in [-1, 1001]) {
        await expectLater(
          PetWssHost.start(
            address: InternetAddress.loopbackIPv4,
            port: 0,
            tls: serverTls(),
            identity: identity(),
            streamStartupBufferMillis: invalid,
          ),
          throwsArgumentError,
        );
      }
      final host = await PetWssHost.start(
        address: InternetAddress.loopbackIPv4,
        port: 0,
        tls: serverTls(),
        identity: identity(),
      );
      final trusted = trustedClient();
      try {
        final url = 'wss://127.0.0.1:${host.port}/v1/pet';
        await expectLater(
          WebSocket.connect(url, headers: {'Authorization': 'Bearer $token'}),
          throwsA(anything),
        );
        await expectLater(
          WebSocket.connect(url, customClient: trusted),
          throwsA(anything),
        );
        await expectLater(
          WebSocket.connect(
            url,
            customClient: trusted,
            headers: {
              'Authorization':
                  'Bearer BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB',
            },
          ),
          throwsA(anything),
        );
        // The certificate only names IP:127.0.0.1, not localhost.
        await expectLater(
          WebSocket.connect(
            'wss://localhost:${host.port}/v1/pet',
            customClient: trusted,
            headers: {'Authorization': 'Bearer $token'},
          ),
          throwsA(anything),
        );
        expect(host.petConnected, isFalse);
      } finally {
        trusted.close(force: true);
        await host.close();
      }
    },
  );

  test(
    'authenticates, negotiates v2, tracks state and stops unavailable audio',
    () async {
      final host = await PetWssHost.start(
        address: InternetAddress.loopbackIPv4,
        port: 0,
        tls: serverTls(),
        identity: identity(),
      );
      final client = trustedClient();
      WebSocket? socket;
      try {
        socket = await WebSocket.connect(
          'wss://127.0.0.1:${host.port}/v1/pet',
          customClient: client,
          headers: {'Authorization': 'Bearer $token'},
        );
        final messages = StreamIterator(socket);
        Future<Map<String, dynamic>> next() async {
          expect(
            await messages.moveNext().timeout(const Duration(seconds: 3)),
            isTrue,
          );
          return jsonDecode(messages.current as String) as Map<String, dynamic>;
        }

        expect((await next())['type'], 'hello.ack');
        socket.add(
          jsonEncode({
            'type': 'pet.hello',
            'fw_version': '1.0',
            'protocol_versions': [2],
            'caps': ['state_v1', 'speech_v1'],
          }),
        );
        expect(await next(), {'type': 'hello.ready', 'version': 2});
        expect(await next(), {'type': 'state.request', 'version': 1});
        expect(host.petConnected, isTrue);
        socket.add(
          jsonEncode({'type': 'pet.state', 'version': 1, 'state': 'awake'}),
        );
        socket.add(jsonEncode({'type': 'stream.start'}));
        expect(await next(), {'type': 'session.end', 'reason': 'unavailable'});
        expect(host.lastDeviceState, 'awake');
        expect(host.stateReceivedAt, isNotNull);
        socket.add(
          Uint8List(1920),
        ); // Already in flight; discarded, never processed.
        socket.add(jsonEncode({'type': 'stream.stop'}));
        expect(await next(), {'type': 'stream.stopped'});
        socket.add(jsonEncode({'type': 'ping'}));
        expect(await next(), {'type': 'pong'});
        await messages.cancel();
      } finally {
        await socket?.close();
        client.close(force: true);
        await host.close();
      }
    },
  );

  test('rejects a second peer and unexpected audio', () async {
    final host = await PetWssHost.start(
      address: InternetAddress.loopbackIPv4,
      port: 0,
      tls: serverTls(),
      identity: identity(),
    );
    final client = trustedClient();
    WebSocket? socket;
    try {
      final url = 'wss://127.0.0.1:${host.port}/v1/pet';
      socket = await WebSocket.connect(
        url,
        customClient: client,
        headers: {'Authorization': 'Bearer $token'},
      );
      final messages = StreamIterator(socket);
      expect(await messages.moveNext(), isTrue);
      socket.add(
        jsonEncode({
          'type': 'pet.hello',
          'fw_version': '1',
          'protocol_versions': [2],
          'caps': [],
        }),
      );
      expect(await messages.moveNext(), isTrue);
      await expectLater(
        WebSocket.connect(
          url,
          customClient: client,
          headers: {'Authorization': 'Bearer $token'},
        ),
        throwsA(anything),
      );
      socket.add(Uint8List(1920));
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 3)),
        isFalse,
      );
      await messages.cancel();
    } finally {
      await socket?.close();
      client.close(force: true);
      await host.close();
    }
  });

  test('rejects ambiguous duplicate-key messages before negotiation', () async {
    final host = await PetWssHost.start(
      address: InternetAddress.loopbackIPv4,
      port: 0,
      tls: serverTls(),
      identity: identity(),
    );
    final client = trustedClient();
    WebSocket? socket;
    try {
      socket = await WebSocket.connect(
        'wss://127.0.0.1:${host.port}/v1/pet',
        customClient: client,
        headers: {'Authorization': 'Bearer $token'},
      );
      final messages = StreamIterator(socket);
      expect(await messages.moveNext(), isTrue); // hello.ack
      socket.add(
        '{"type":"pet.hello","type":"pet.hello","fw_version":"1","protocol_versions":[2],"caps":[]}',
      );
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 3)),
        isFalse,
      );
      expect(host.petConnected, isFalse);
      await messages.cancel();
    } finally {
      await socket?.close();
      client.close(force: true);
      await host.close();
    }
  });

  test(
    'delivers only after capture stop and matching speaker readiness',
    () async {
      final engine = FakeTurnEngine();
      final host = await PetWssHost.start(
        address: InternetAddress.loopbackIPv4,
        port: 0,
        tls: serverTls(),
        identity: identity(),
        engine: engine,
      );
      final client = trustedClient();
      final socket = await WebSocket.connect(
        'wss://127.0.0.1:${host.port}/v1/pet',
        customClient: client,
        headers: {'Authorization': 'Bearer $token'},
      );
      final messages = StreamIterator(socket);
      Future<dynamic> next() async {
        expect(
          await messages.moveNext().timeout(const Duration(seconds: 3)),
          isTrue,
        );
        final value = messages.current;
        return value is String ? jsonDecode(value) : value;
      }

      try {
        await next();
        socket.add(
          jsonEncode({
            'type': 'pet.hello',
            'fw_version': '1',
            'protocol_versions': [2],
            'caps': ['speech_v1'],
          }),
        );
        expect((await next())['type'], 'hello.ready');
        socket.add(jsonEncode({'type': 'stream.start'}));
        expect((await next())['type'], 'stream.ready');
        socket.add(Uint8List(1920));
        socket.add(jsonEncode({'type': 'ping'}));
        expect(await next(), {'type': 'pong'});
        engine.result.complete(Uint8List(1920));
        expect(await next(), {'type': 'session.end', 'reason': 'speech'});
        socket.add(jsonEncode({'type': 'stream.stop'}));
        expect((await next())['type'], 'stream.stopped');
        final prepare = await next() as Map<String, dynamic>;
        expect(prepare['type'], 'speech.prepare');
        expect(prepare['samples'], 960);
        socket.add(jsonEncode({'type': 'ping'}));
        expect(await next(), {'type': 'pong'});
        socket.add(jsonEncode({'type': 'speech.ready', 'id': prepare['id']}));
        expect((await next() as List<int>).length, 960);
        expect((await next() as List<int>).length, 960);
        expect(await next(), {'type': 'speech.end', 'id': prepare['id']});
        socket.add(
          jsonEncode({
            'type': 'speech.done',
            'id': prepare['id'],
            'status': 'completed',
          }),
        );
        socket.add(jsonEncode({'type': 'ping'}));
        expect(await next(), {'type': 'pong'});
      } finally {
        await messages.cancel();
        await socket.close();
        client.close(force: true);
        await host.close();
      }
    },
  );

  test(
    'negotiated stream waits for readiness and sends before synthesis ends',
    () async {
      final engine = StreamingFakeEngine();
      final host = await PetWssHost.start(
        address: InternetAddress.loopbackIPv4,
        port: 0,
        tls: serverTls(),
        identity: identity(),
        engine: engine,
      );
      final client = trustedClient();
      final socket = await WebSocket.connect(
        'wss://127.0.0.1:${host.port}/v1/pet',
        customClient: client,
        headers: {'Authorization': 'Bearer $token'},
      );
      final messages = StreamIterator(socket);
      Future<dynamic> next() async {
        expect(
          await messages.moveNext().timeout(const Duration(seconds: 3)),
          isTrue,
        );
        final value = messages.current;
        return value is String ? jsonDecode(value) : value;
      }

      try {
        await next();
        socket.add(
          jsonEncode({
            'type': 'pet.hello',
            'fw_version': '1',
            'protocol_versions': [2],
            'caps': ['speech_v1', 'speech_stream_v1'],
          }),
        );
        expect((await next())['type'], 'hello.ready');
        socket.add(jsonEncode({'type': 'stream.start'}));
        expect((await next())['type'], 'stream.ready');
        socket.add(Uint8List(1920));
        expect(await next(), {'type': 'session.end', 'reason': 'speech'});
        expect(engine.sourceStarted.isCompleted, isFalse);
        socket.add(jsonEncode({'type': 'stream.stop'}));
        expect(await next(), {'type': 'stream.stopped'});
        final prepare = await next() as Map<String, dynamic>;
        expect(prepare['type'], 'speech.stream.prepare');
        expect(prepare['max_samples'], 1440000);
        // Synthesis overlaps the handshake, but PCM remains withheld.
        expect(engine.sourceStarted.isCompleted, isTrue);
        socket.add(jsonEncode({'type': 'ping'}));
        expect(await next(), {'type': 'pong'});
        socket.add(jsonEncode({'type': 'speech.ready', 'id': prepare['id']}));
        await engine.sourceStarted.future.timeout(const Duration(seconds: 3));
        engine.source.add(Uint8List(1000));
        final first = await next() as List<int>;
        expect(first.length, 960);
        var receivedBytes = first.length;
        // The first frame was sent before the second chunk existed.
        engine.source.add(Uint8List(1000));
        unawaited(engine.source.close());
        while (true) {
          final item = await next();
          if (item is List<int>) {
            expect(item.length, inInclusiveRange(2, 960));
            expect(item.length.isEven, isTrue);
            receivedBytes += item.length;
            continue;
          }
          expect(item, {
            'type': 'speech.stream.end',
            'id': prepare['id'],
            'samples': receivedBytes ~/ 2,
          });
          break;
        }
        socket.add(
          jsonEncode({
            'type': 'speech.done',
            'id': prepare['id'],
            'status': 'completed',
          }),
        );
        expect(
          await engine.playback.future.timeout(const Duration(seconds: 3)),
          isTrue,
        );
      } finally {
        await messages.cancel();
        await socket.close();
        client.close(force: true);
        await host.close();
      }
    },
  );

  test('stream capability absent retains complete PCM fallback', () async {
    final engine = StreamingFakeEngine();
    final host = await PetWssHost.start(
      address: InternetAddress.loopbackIPv4,
      port: 0,
      tls: serverTls(),
      identity: identity(),
      engine: engine,
    );
    final client = trustedClient();
    final socket = await WebSocket.connect(
      'wss://127.0.0.1:${host.port}/v1/pet',
      customClient: client,
      headers: {'Authorization': 'Bearer $token'},
    );
    final messages = StreamIterator(socket);
    Future<dynamic> next() async {
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 3)),
        isTrue,
      );
      final value = messages.current;
      return value is String ? jsonDecode(value) : value;
    }

    try {
      await next();
      socket.add(
        jsonEncode({
          'type': 'pet.hello',
          'fw_version': '1',
          'protocol_versions': [2],
          'caps': ['speech_v1'],
        }),
      );
      await next();
      socket.add(jsonEncode({'type': 'stream.start'}));
      await next();
      socket.add(Uint8List(1920));
      expect(await next(), {'type': 'session.end', 'reason': 'speech'});
      socket.add(jsonEncode({'type': 'stream.stop'}));
      await next();
      final prepare = await next() as Map<String, dynamic>;
      expect(prepare['type'], 'speech.prepare');
      expect(engine.sourceStarted.isCompleted, isFalse);
      socket.add(jsonEncode({'type': 'speech.ready', 'id': prepare['id']}));
      expect((await next() as List<int>).length, 960);
      expect((await next() as List<int>).length, 960);
      expect(await next(), {'type': 'speech.end', 'id': prepare['id']});
      socket.add(
        jsonEncode({
          'type': 'speech.done',
          'id': prepare['id'],
          'status': 'completed',
        }),
      );
      expect(
        await engine.playback.future.timeout(const Duration(seconds: 3)),
        isTrue,
      );
    } finally {
      await messages.cancel();
      await socket.close();
      client.close(force: true);
      await host.close();
    }
  });

  test('streaming busy result never starts the producer', () async {
    final engine = StreamingFakeEngine();
    final host = await PetWssHost.start(
      address: InternetAddress.loopbackIPv4,
      port: 0,
      tls: serverTls(),
      identity: identity(),
      engine: engine,
    );
    final client = trustedClient();
    final socket = await WebSocket.connect(
      'wss://127.0.0.1:${host.port}/v1/pet',
      customClient: client,
      headers: {'Authorization': 'Bearer $token'},
    );
    final messages = StreamIterator(socket);
    Future<dynamic> next() async {
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 3)),
        isTrue,
      );
      final value = messages.current;
      return value is String ? jsonDecode(value) : value;
    }

    try {
      await next();
      socket.add(
        jsonEncode({
          'type': 'pet.hello',
          'fw_version': '1',
          'protocol_versions': [2],
          'caps': ['speech_v1', 'speech_stream_v1'],
        }),
      );
      await next();
      socket.add(jsonEncode({'type': 'stream.start'}));
      await next();
      socket.add(Uint8List(1920));
      await next();
      socket.add(jsonEncode({'type': 'stream.stop'}));
      await next();
      final prepare = await next() as Map<String, dynamic>;
      expect(prepare['type'], 'speech.stream.prepare');
      socket.add(
        jsonEncode({
          'type': 'speech.done',
          'id': prepare['id'],
          'status': 'busy',
        }),
      );
      expect(
        await engine.playback.future.timeout(const Duration(seconds: 3)),
        isFalse,
      );
      expect(engine.sourceStarted.isCompleted, isTrue);
      await engine.sourceCancelled.future.timeout(const Duration(seconds: 3));
      socket.add(jsonEncode({'type': 'ping'}));
      expect(await next(), {'type': 'pong'});
    } finally {
      await messages.cancel();
      await socket.close();
      client.close(force: true);
      await host.close();
    }
  });

  test(
    'stream producer failure cancels and never reports completion',
    () async {
      final engine = StreamingFakeEngine();
      final host = await PetWssHost.start(
        address: InternetAddress.loopbackIPv4,
        port: 0,
        tls: serverTls(),
        identity: identity(),
        engine: engine,
      );
      final client = trustedClient();
      final socket = await WebSocket.connect(
        'wss://127.0.0.1:${host.port}/v1/pet',
        customClient: client,
        headers: {'Authorization': 'Bearer $token'},
      );
      final messages = StreamIterator(socket);
      Future<dynamic> next() async {
        expect(
          await messages.moveNext().timeout(const Duration(seconds: 3)),
          isTrue,
        );
        final value = messages.current;
        return value is String ? jsonDecode(value) : value;
      }

      try {
        await next();
        socket.add(
          jsonEncode({
            'type': 'pet.hello',
            'fw_version': '1',
            'protocol_versions': [2],
            'caps': ['speech_v1', 'speech_stream_v1'],
          }),
        );
        await next();
        socket.add(jsonEncode({'type': 'stream.start'}));
        await next();
        socket.add(Uint8List(1920));
        await next();
        socket.add(jsonEncode({'type': 'stream.stop'}));
        await next();
        final prepare = await next() as Map<String, dynamic>;
        socket.add(jsonEncode({'type': 'speech.ready', 'id': prepare['id']}));
        await engine.sourceStarted.future.timeout(const Duration(seconds: 3));
        engine.source.add(Uint8List(960));
        expect((await next() as List<int>).length, 960);
        engine.source.addError(StateError('synthetic failure'));
        while (true) {
          final item = await next();
          if (item is List<int>) {
            expect(item.length, 960);
            continue;
          }
          expect(item, {'type': 'speech.cancel', 'id': prepare['id']});
          break;
        }
        expect(
          await messages.moveNext().timeout(const Duration(seconds: 3)),
          isFalse,
        );
        expect(engine.playback.isCompleted, isFalse);
      } finally {
        await messages.cancel();
        await socket.close();
        client.close(force: true);
        await host.close();
      }
    },
  );

  test('producer failure before readiness cancels without PCM', () async {
    final engine = StreamingFakeEngine();
    final host = await PetWssHost.start(
      address: InternetAddress.loopbackIPv4,
      port: 0,
      tls: serverTls(),
      identity: identity(),
      engine: engine,
      experimentalLeadWait: true,
    );
    final client = trustedClient();
    final socket = await WebSocket.connect(
      'wss://127.0.0.1:${host.port}/v1/pet',
      customClient: client,
      headers: {'Authorization': 'Bearer $token'},
    );
    final messages = StreamIterator(socket);
    Future<dynamic> next() async {
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 3)),
        isTrue,
      );
      final value = messages.current;
      return value is String ? jsonDecode(value) : value;
    }

    try {
      await next();
      socket.add(
        jsonEncode({
          'type': 'pet.hello',
          'fw_version': '1',
          'protocol_versions': [2],
          'caps': ['speech_v1', 'speech_stream_v1'],
        }),
      );
      await next();
      socket.add(jsonEncode({'type': 'stream.start'}));
      await next();
      socket.add(Uint8List(1920));
      await next();
      socket.add(jsonEncode({'type': 'stream.stop'}));
      await next();
      final prepare = await next() as Map<String, dynamic>;
      await engine.sourceStarted.future.timeout(const Duration(seconds: 3));
      engine.source.addError(StateError('failure before ready'));
      expect(await next(), {'type': 'speech.cancel', 'id': prepare['id']});
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 3)),
        isFalse,
      );
      expect(engine.playback.isCompleted, isFalse);
    } finally {
      await messages.cancel();
      await socket.close();
      client.close(force: true);
      await host.close();
    }
  });

  test('stream source event count is bounded even for tiny chunks', () async {
    final engine = StreamingFakeEngine();
    final host = await PetWssHost.start(
      address: InternetAddress.loopbackIPv4,
      port: 0,
      tls: serverTls(),
      identity: identity(),
      engine: engine,
    );
    final client = trustedClient();
    final socket = await WebSocket.connect(
      'wss://127.0.0.1:${host.port}/v1/pet',
      customClient: client,
      headers: {'Authorization': 'Bearer $token'},
    );
    final messages = StreamIterator(socket);
    Future<dynamic> next() async {
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 3)),
        isTrue,
      );
      final value = messages.current;
      return value is String ? jsonDecode(value) : value;
    }

    try {
      await next();
      socket.add(
        jsonEncode({
          'type': 'pet.hello',
          'fw_version': '1',
          'protocol_versions': [2],
          'caps': ['speech_v1', 'speech_stream_v1'],
        }),
      );
      await next();
      socket.add(jsonEncode({'type': 'stream.start'}));
      await next();
      socket.add(Uint8List(1920));
      await next();
      socket.add(jsonEncode({'type': 'stream.stop'}));
      await next();
      final prepare = await next() as Map<String, dynamic>;
      socket.add(jsonEncode({'type': 'speech.ready', 'id': prepare['id']}));
      await engine.sourceStarted.future.timeout(const Duration(seconds: 3));
      for (var i = 0; i <= SpeechStreamDelivery.maxChunks; i++) {
        engine.source.add(Uint8List(2));
      }
      expect(await next(), {'type': 'speech.cancel', 'id': prepare['id']});
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 3)),
        isFalse,
      );
      expect(engine.playback.isCompleted, isFalse);
    } finally {
      await messages.cancel();
      await socket.close();
      client.close(force: true);
      await host.close();
    }
  });

  test(
    'streaming disconnect cancels the source without reporting completion',
    () async {
      final engine = StreamingFakeEngine();
      final host = await PetWssHost.start(
        address: InternetAddress.loopbackIPv4,
        port: 0,
        tls: serverTls(),
        identity: identity(),
        engine: engine,
      );
      final client = trustedClient();
      final socket = await WebSocket.connect(
        'wss://127.0.0.1:${host.port}/v1/pet',
        customClient: client,
        headers: {'Authorization': 'Bearer $token'},
      );
      final messages = StreamIterator(socket);
      Future<dynamic> next() async {
        expect(
          await messages.moveNext().timeout(const Duration(seconds: 3)),
          isTrue,
        );
        final value = messages.current;
        return value is String ? jsonDecode(value) : value;
      }

      try {
        await next();
        socket.add(
          jsonEncode({
            'type': 'pet.hello',
            'fw_version': '1',
            'protocol_versions': [2],
            'caps': ['speech_v1', 'speech_stream_v1'],
          }),
        );
        await next();
        socket.add(jsonEncode({'type': 'stream.start'}));
        await next();
        socket.add(Uint8List(1920));
        await next();
        socket.add(jsonEncode({'type': 'stream.stop'}));
        await next();
        final prepare = await next() as Map<String, dynamic>;
        socket.add(jsonEncode({'type': 'speech.ready', 'id': prepare['id']}));
        await engine.sourceStarted.future.timeout(const Duration(seconds: 3));
        engine.source.add(Uint8List(960));
        expect((await next() as List<int>).length, 960);
        await messages.cancel();
        await socket.close();
        await engine.sourceCancelled.future.timeout(const Duration(seconds: 3));
        expect(engine.playback.isCompleted, isFalse);
      } finally {
        await messages.cancel();
        await socket.close();
        client.close(force: true);
        await host.close();
      }
    },
  );

  test(
    'late synthesis chunks are padded with bounded silence at frame pace',
    () async {
      final engine = StreamingFakeEngine();
      final host = await PetWssHost.start(
        address: InternetAddress.loopbackIPv4,
        port: 0,
        tls: serverTls(),
        identity: identity(),
        engine: engine,
        experimentalLeadWait: false,
      );
      final client = trustedClient();
      final socket = await WebSocket.connect(
        'wss://127.0.0.1:${host.port}/v1/pet',
        customClient: client,
        headers: {'Authorization': 'Bearer $token'},
      );
      final messages = StreamIterator(socket);
      Future<dynamic> next() async {
        expect(
          await messages.moveNext().timeout(const Duration(seconds: 3)),
          isTrue,
        );
        final value = messages.current;
        return value is String ? jsonDecode(value) : value;
      }

      try {
        await next();
        socket.add(
          jsonEncode({
            'type': 'pet.hello',
            'fw_version': '1',
            'protocol_versions': [2],
            'caps': ['speech_v1', 'speech_stream_v1'],
          }),
        );
        await next();
        socket.add(jsonEncode({'type': 'stream.start'}));
        await next();
        socket.add(Uint8List(1920));
        await next();
        socket.add(jsonEncode({'type': 'stream.stop'}));
        await next();
        final prepare = await next() as Map<String, dynamic>;
        expect(prepare['type'], 'speech.stream.prepare');
        socket.add(jsonEncode({'type': 'speech.ready', 'id': prepare['id']}));
        await engine.sourceStarted.future.timeout(const Duration(seconds: 3));
        engine.source.add(Uint8List.fromList(List.filled(9600, 0x11)));
        for (var i = 0; i < 10; i++) {
          expect(
            (await next() as List<int>).every((byte) => byte == 0x11),
            isTrue,
          );
        }
        // Leave the producer quiet for several audio frames. The wire must keep
        // receiving 20 ms frames rather than waiting for the next chunk.
        final releaseLateChunk = Future<void>.delayed(
          const Duration(milliseconds: 120),
          () {
            engine.source.add(Uint8List.fromList(List.filled(960, 0x22)));
            unawaited(engine.source.close());
          },
        );
        var silentFrames = 0;
        var sawSecondAudio = false;
        var totalFrames = 10;
        while (true) {
          final item = await next();
          if (item is List<int>) {
            expect(item.length, 960);
            totalFrames++;
            if (item.every((byte) => byte == 0x11)) {
              // First frame above; the second real chunk uses 0x22.
              fail('Unexpected duplicate first chunk');
            } else if (item.every((byte) => byte == 0x22)) {
              sawSecondAudio = true;
            } else {
              expect(item.every((byte) => byte == 0), isTrue);
              silentFrames++;
            }
            continue;
          }
          expect(sawSecondAudio, isTrue);
          expect(silentFrames, greaterThanOrEqualTo(2));
          expect(item, {
            'type': 'speech.stream.end',
            'id': prepare['id'],
            'samples': (silentFrames + 11) * 480,
          });
          break;
        }
        socket.add(
          jsonEncode({
            'type': 'speech.done',
            'id': prepare['id'],
            'status': 'completed',
          }),
        );
        await releaseLateChunk;
        expect(
          await engine.playback.future.timeout(const Duration(seconds: 3)),
          isTrue,
        );
        expect(totalFrames, silentFrames + 11);
      } finally {
        await messages.cancel();
        await socket.close();
        client.close(force: true);
        await host.close();
      }
    },
  );

  test(
    'startup buffer waits for more audio and ends early when complete',
    () async {
      final engine = StreamingFakeEngine();
      final host = await PetWssHost.start(
        address: InternetAddress.loopbackIPv4,
        port: 0,
        tls: serverTls(),
        identity: identity(),
        engine: engine,
        streamStartupBufferMillis: 400,
      );
      final client = trustedClient();
      final socket = await WebSocket.connect(
        'wss://127.0.0.1:${host.port}/v1/pet',
        customClient: client,
        headers: {'Authorization': 'Bearer $token'},
      );
      final messages = StreamIterator(socket);
      Future<dynamic> next() async {
        expect(
          await messages.moveNext().timeout(const Duration(seconds: 3)),
          isTrue,
        );
        final value = messages.current;
        return value is String ? jsonDecode(value) : value;
      }

      try {
        await next();
        socket.add(
          jsonEncode({
            'type': 'pet.hello',
            'fw_version': '1',
            'protocol_versions': [2],
            'caps': ['speech_v1', 'speech_stream_v1'],
          }),
        );
        await next();
        socket.add(jsonEncode({'type': 'stream.start'}));
        await next();
        socket.add(Uint8List(1920));
        await next();
        socket.add(jsonEncode({'type': 'stream.stop'}));
        await next();
        final prepare = await next() as Map<String, dynamic>;
        socket.add(jsonEncode({'type': 'speech.ready', 'id': prepare['id']}));
        await engine.sourceStarted.future.timeout(const Duration(seconds: 3));
        engine.source.add(Uint8List.fromList(List.filled(960, 0x11)));
        await Future<void>.delayed(const Duration(milliseconds: 80));
        socket.add(jsonEncode({'type': 'ping'}));
        // A PCM frame here would mean the startup wait was bypassed.
        expect(await next(), {'type': 'pong'});
        engine.source.add(Uint8List.fromList(List.filled(960, 0x22)));
        unawaited(engine.source.close());
        expect((await next() as List<int>).every((b) => b == 0x11), isTrue);
        expect((await next() as List<int>).every((b) => b == 0x22), isTrue);
        expect(await next(), {
          'type': 'speech.stream.end',
          'id': prepare['id'],
          'samples': 960,
        });
        socket.add(
          jsonEncode({
            'type': 'speech.done',
            'id': prepare['id'],
            'status': 'completed',
          }),
        );
        expect(
          await engine.playback.future.timeout(const Duration(seconds: 3)),
          isTrue,
        );
      } finally {
        await messages.cancel();
        await socket.close();
        client.close(force: true);
        await host.close();
      }
    },
  );

  test(
    'experimental lead wait avoids early silence for short producer gaps',
    () async {
      final engine = StreamingFakeEngine();
      final host = await PetWssHost.start(
        address: InternetAddress.loopbackIPv4,
        port: 0,
        tls: serverTls(),
        identity: identity(),
        engine: engine,
        experimentalLeadWait: true,
      );
      final client = trustedClient();
      final socket = await WebSocket.connect(
        'wss://127.0.0.1:${host.port}/v1/pet',
        customClient: client,
        headers: {'Authorization': 'Bearer $token'},
      );
      final messages = StreamIterator(socket);
      Future<dynamic> next() async {
        expect(
          await messages.moveNext().timeout(const Duration(seconds: 3)),
          isTrue,
        );
        final value = messages.current;
        return value is String ? jsonDecode(value) : value;
      }

      try {
        await next();
        socket.add(
          jsonEncode({
            'type': 'pet.hello',
            'fw_version': '1',
            'protocol_versions': [2],
            'caps': ['speech_v1', 'speech_stream_v1'],
          }),
        );
        await next();
        socket.add(jsonEncode({'type': 'stream.start'}));
        await next();
        socket.add(Uint8List(1920));
        await next();
        socket.add(jsonEncode({'type': 'stream.stop'}));
        await next();
        final prepare = await next() as Map<String, dynamic>;
        socket.add(jsonEncode({'type': 'speech.ready', 'id': prepare['id']}));
        await engine.sourceStarted.future.timeout(const Duration(seconds: 3));
        engine.source.add(Uint8List.fromList(List.filled(9600, 0x11)));
        for (var i = 0; i < 10; i++) {
          expect((await next() as List<int>).every((b) => b == 0x11), isTrue);
        }
        // Keep a partial callback until a complete frame is available when
        // earlier audio still provides a playback cushion.
        engine.source.add(Uint8List.fromList(List.filled(100, 0x22)));
        await Future<void>.delayed(const Duration(milliseconds: 60));
        engine.source.add(Uint8List.fromList(List.filled(860, 0x22)));
        unawaited(engine.source.close());
        expect((await next() as List<int>).every((b) => b == 0x22), isTrue);
        expect(await next(), {
          'type': 'speech.stream.end',
          'id': prepare['id'],
          'samples': 5280,
        });
        socket.add(
          jsonEncode({
            'type': 'speech.done',
            'id': prepare['id'],
            'status': 'completed',
          }),
        );
        expect(
          await engine.playback.future.timeout(const Duration(seconds: 3)),
          isTrue,
        );
      } finally {
        await messages.cancel();
        await socket.close();
        client.close(force: true);
        await host.close();
      }
    },
  );

  test('experimental lead wait still cancels a sustained stall', () async {
    final engine = StreamingFakeEngine();
    final host = await PetWssHost.start(
      address: InternetAddress.loopbackIPv4,
      port: 0,
      tls: serverTls(),
      identity: identity(),
      engine: engine,
      experimentalLeadWait: true,
    );
    final client = trustedClient();
    final socket = await WebSocket.connect(
      'wss://127.0.0.1:${host.port}/v1/pet',
      customClient: client,
      headers: {'Authorization': 'Bearer $token'},
    );
    final messages = StreamIterator(socket);
    Future<dynamic> next() async {
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 4)),
        isTrue,
      );
      final value = messages.current;
      return value is String ? jsonDecode(value) : value;
    }

    try {
      await next();
      socket.add(
        jsonEncode({
          'type': 'pet.hello',
          'fw_version': '1',
          'protocol_versions': [2],
          'caps': ['speech_v1', 'speech_stream_v1'],
        }),
      );
      await next();
      socket.add(jsonEncode({'type': 'stream.start'}));
      await next();
      socket.add(Uint8List(1920));
      await next();
      socket.add(jsonEncode({'type': 'stream.stop'}));
      await next();
      final prepare = await next() as Map<String, dynamic>;
      socket.add(jsonEncode({'type': 'speech.ready', 'id': prepare['id']}));
      await engine.sourceStarted.future.timeout(const Duration(seconds: 3));
      engine.source.add(Uint8List.fromList(List.filled(9600, 0x11)));
      var silenceFrames = 0;
      while (true) {
        final item = await next();
        if (item is List<int>) {
          if (item.every((b) => b == 0)) silenceFrames++;
          continue;
        }
        expect(item, {'type': 'speech.cancel', 'id': prepare['id']});
        break;
      }
      expect(silenceFrames, 75);
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 3)),
        isFalse,
      );
      expect(engine.playback.isCompleted, isFalse);
    } finally {
      await messages.cancel();
      await socket.close();
      client.close(force: true);
      await host.close();
    }
  });

  test('experimental lead wait pads only near the playback deadline', () async {
    final engine = StreamingFakeEngine();
    final host = await PetWssHost.start(
      address: InternetAddress.loopbackIPv4,
      port: 0,
      tls: serverTls(),
      identity: identity(),
      engine: engine,
      experimentalLeadWait: true,
      streamStartupBufferMillis: 0,
    );
    final client = trustedClient();
    final socket = await WebSocket.connect(
      'wss://127.0.0.1:${host.port}/v1/pet',
      customClient: client,
      headers: {'Authorization': 'Bearer $token'},
    );
    final messages = StreamIterator(socket);
    Future<dynamic> next() async {
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 4)),
        isTrue,
      );
      final value = messages.current;
      return value is String ? jsonDecode(value) : value;
    }

    try {
      await next();
      socket.add(
        jsonEncode({
          'type': 'pet.hello',
          'fw_version': '1',
          'protocol_versions': [2],
          'caps': ['speech_v1', 'speech_stream_v1'],
        }),
      );
      await next();
      socket.add(jsonEncode({'type': 'stream.start'}));
      await next();
      socket.add(Uint8List(1920));
      await next();
      socket.add(jsonEncode({'type': 'stream.stop'}));
      await next();
      final prepare = await next() as Map<String, dynamic>;
      socket.add(jsonEncode({'type': 'speech.ready', 'id': prepare['id']}));
      await engine.sourceStarted.future.timeout(const Duration(seconds: 3));
      // 800 ms of audio, followed by a second chunk at about 900 ms. The
      // initial 200 ms wire lead must not cause an extra 200 ms of silence.
      engine.source.add(Uint8List.fromList(List.filled(38400, 0x11)));
      final release = Future<void>.delayed(
        const Duration(milliseconds: 900),
        () {
          engine.source.add(Uint8List.fromList(List.filled(960, 0x22)));
          unawaited(engine.source.close());
        },
      );
      var silenceFrames = 0, firstFrames = 0, secondFrames = 0;
      while (true) {
        final item = await next();
        if (item is List<int>) {
          if (item.every((b) => b == 0x11)) {
            firstFrames++;
          } else if (item.every((b) => b == 0x22)) {
            secondFrames++;
          } else {
            expect(item.every((b) => b == 0), isTrue);
            silenceFrames++;
          }
          continue;
        }
        expect(firstFrames, 40);
        expect(secondFrames, 1);
        expect(silenceFrames, inInclusiveRange(1, 11));
        expect(item, {
          'type': 'speech.stream.end',
          'id': prepare['id'],
          'samples': (41 + silenceFrames) * 480,
        });
        break;
      }
      await release;
      socket.add(
        jsonEncode({
          'type': 'speech.done',
          'id': prepare['id'],
          'status': 'completed',
        }),
      );
      expect(
        await engine.playback.future.timeout(const Duration(seconds: 3)),
        isTrue,
      );
    } finally {
      await messages.cancel();
      await socket.close();
      client.close(force: true);
      await host.close();
    }
  });

  test(
    'disconnect during experimental lead wait cancels the producer',
    () async {
      final engine = StreamingFakeEngine();
      final host = await PetWssHost.start(
        address: InternetAddress.loopbackIPv4,
        port: 0,
        tls: serverTls(),
        identity: identity(),
        engine: engine,
        experimentalLeadWait: true,
      );
      final client = trustedClient();
      final socket = await WebSocket.connect(
        'wss://127.0.0.1:${host.port}/v1/pet',
        customClient: client,
        headers: {'Authorization': 'Bearer $token'},
      );
      final messages = StreamIterator(socket);
      Future<dynamic> next() async {
        expect(
          await messages.moveNext().timeout(const Duration(seconds: 3)),
          isTrue,
        );
        final value = messages.current;
        return value is String ? jsonDecode(value) : value;
      }

      try {
        await next();
        socket.add(
          jsonEncode({
            'type': 'pet.hello',
            'fw_version': '1',
            'protocol_versions': [2],
            'caps': ['speech_v1', 'speech_stream_v1'],
          }),
        );
        await next();
        socket.add(jsonEncode({'type': 'stream.start'}));
        await next();
        socket.add(Uint8List(1920));
        await next();
        socket.add(jsonEncode({'type': 'stream.stop'}));
        await next();
        final prepare = await next() as Map<String, dynamic>;
        socket.add(jsonEncode({'type': 'speech.ready', 'id': prepare['id']}));
        await engine.sourceStarted.future.timeout(const Duration(seconds: 3));
        engine.source.add(Uint8List(9600));
        for (var i = 0; i < 10; i++) {
          expect((await next() as List<int>).length, 960);
        }
        await messages.cancel();
        await socket.close();
        await engine.sourceCancelled.future.timeout(const Duration(seconds: 3));
        expect(engine.playback.isCompleted, isFalse);
      } finally {
        await messages.cancel();
        await socket.close();
        client.close(force: true);
        await host.close();
      }
    },
  );

  test('stalled synthesis cancels after bounded silence', () async {
    final engine = StreamingFakeEngine();
    final host = await PetWssHost.start(
      address: InternetAddress.loopbackIPv4,
      port: 0,
      tls: serverTls(),
      identity: identity(),
      engine: engine,
    );
    final client = trustedClient();
    final socket = await WebSocket.connect(
      'wss://127.0.0.1:${host.port}/v1/pet',
      customClient: client,
      headers: {'Authorization': 'Bearer $token'},
    );
    final messages = StreamIterator(socket);
    Future<dynamic> next() async {
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 3)),
        isTrue,
      );
      final value = messages.current;
      return value is String ? jsonDecode(value) : value;
    }

    try {
      await next();
      socket.add(
        jsonEncode({
          'type': 'pet.hello',
          'fw_version': '1',
          'protocol_versions': [2],
          'caps': ['speech_v1', 'speech_stream_v1'],
        }),
      );
      await next();
      socket.add(jsonEncode({'type': 'stream.start'}));
      await next();
      socket.add(Uint8List(1920));
      await next();
      socket.add(jsonEncode({'type': 'stream.stop'}));
      await next();
      final prepare = await next() as Map<String, dynamic>;
      socket.add(jsonEncode({'type': 'speech.ready', 'id': prepare['id']}));
      await engine.sourceStarted.future.timeout(const Duration(seconds: 3));
      engine.source.add(Uint8List.fromList(List.filled(960, 0x11)));
      expect((await next() as List<int>).every((byte) => byte == 0x11), isTrue);
      var silenceFrames = 0;
      while (true) {
        final item = await next();
        if (item is List<int>) {
          expect(item.every((byte) => byte == 0), isTrue);
          silenceFrames++;
          continue;
        }
        expect(item, {'type': 'speech.cancel', 'id': prepare['id']});
        break;
      }
      expect(silenceFrames, inInclusiveRange(60, 85));
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 3)),
        isFalse,
      );
      expect(engine.playback.isCompleted, isFalse);
    } finally {
      await messages.cancel();
      await socket.close();
      client.close(force: true);
      await host.close();
    }
  });

  test(
    'busy speaker never receives PCM and session remains responsive',
    () async {
      final engine = FakeTurnEngine();
      final host = await PetWssHost.start(
        address: InternetAddress.loopbackIPv4,
        port: 0,
        tls: serverTls(),
        identity: identity(),
        engine: engine,
      );
      final client = trustedClient();
      final socket = await WebSocket.connect(
        'wss://127.0.0.1:${host.port}/v1/pet',
        customClient: client,
        headers: {'Authorization': 'Bearer $token'},
      );
      final messages = StreamIterator(socket);
      Future<Map<String, dynamic>> next() async {
        expect(
          await messages.moveNext().timeout(const Duration(seconds: 3)),
          isTrue,
        );
        return jsonDecode(messages.current as String) as Map<String, dynamic>;
      }

      try {
        await next();
        socket.add(
          jsonEncode({
            'type': 'pet.hello',
            'fw_version': '1',
            'protocol_versions': [2],
            'caps': ['speech_v1'],
          }),
        );
        await next();
        socket.add(jsonEncode({'type': 'stream.start'}));
        await next();
        socket.add(Uint8List(1920));
        socket.add(jsonEncode({'type': 'ping'}));
        expect(await next(), {'type': 'pong'});
        engine.result.complete(Uint8List(1920));
        expect((await next())['type'], 'session.end');
        socket.add(jsonEncode({'type': 'stream.stop'}));
        await next();
        final prepare = await next();
        socket.add(
          jsonEncode({
            'type': 'speech.done',
            'id': prepare['id'],
            'status': 'busy',
          }),
        );
        socket.add(jsonEncode({'type': 'ping'}));
        expect(await next(), {'type': 'pong'});
      } finally {
        await messages.cancel();
        await socket.close();
        client.close(force: true);
        await host.close();
      }
    },
  );

  test(
    'accepts correlated device intent result without disconnecting',
    () async {
      final engine = ReactionEngine();
      final host = await PetWssHost.start(
        address: InternetAddress.loopbackIPv4,
        port: 0,
        tls: serverTls(),
        identity: identity(),
        engine: engine,
      );
      final client = trustedClient();
      final socket = await WebSocket.connect(
        'wss://127.0.0.1:${host.port}/v1/pet',
        customClient: client,
        headers: {'Authorization': 'Bearer $token'},
      );
      final messages = StreamIterator(socket);
      Future<Map<String, dynamic>> next() async {
        expect(
          await messages.moveNext().timeout(const Duration(seconds: 3)),
          isTrue,
        );
        return jsonDecode(messages.current as String) as Map<String, dynamic>;
      }

      final llm = OpenRouterDecisionClient(
        preset: '@preset/test',
        transport: FakeTransport(response('react', {'emotion': 'happy'})),
      );
      try {
        await next();
        socket.add(
          jsonEncode({
            'type': 'pet.hello',
            'fw_version': '1',
            'protocol_versions': [2],
            'caps': ['express'],
          }),
        );
        await next();
        final decision = await llm.decide(
          apiKey: 'key',
          finalTranscript: 'hello',
          allowRest: false,
          allowSpeech: true,
          inConversation: false,
        );
        engine.sink!(decision);
        final intent = await next();
        expect(intent['type'], 'pet.intent');
        socket.add(
          jsonEncode({
            'type': 'pet.intent_result',
            'version': 2,
            'id': intent['id'],
            'status': 'started',
          }),
        );
        socket.add(jsonEncode({'type': 'ping'}));
        expect(await next(), {'type': 'pong'});
      } finally {
        llm.close();
        await messages.cancel();
        await socket.close();
        client.close(force: true);
        await host.close();
      }
    },
  );

  test('rest intent is delivered only after capture stops', () async {
    final engine = ReactionEngine();
    final host = await PetWssHost.start(
      address: InternetAddress.loopbackIPv4,
      port: 0,
      tls: serverTls(),
      identity: identity(),
      engine: engine,
    );
    final client = trustedClient();
    final socket = await WebSocket.connect(
      'wss://127.0.0.1:${host.port}/v1/pet',
      customClient: client,
      headers: {'Authorization': 'Bearer $token'},
    );
    final messages = StreamIterator(socket);
    Future<Map<String, dynamic>> next() async {
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 3)),
        isTrue,
      );
      return jsonDecode(messages.current as String) as Map<String, dynamic>;
    }

    final llm = OpenRouterDecisionClient(
      preset: '@preset/test',
      transport: FakeTransport(response('enter_rest', {})),
    );
    try {
      await next();
      socket.add(
        jsonEncode({
          'type': 'pet.hello',
          'fw_version': '1',
          'protocol_versions': [2],
          'caps': ['rest'],
        }),
      );
      await next();
      socket.add(jsonEncode({'type': 'stream.start'}));
      await next();
      socket.add(Uint8List(1920));
      await engine.processingStarted.future.timeout(const Duration(seconds: 3));
      final decision = await llm.decide(
        apiKey: 'key',
        finalTranscript: 'go to sleep',
        allowRest: true,
        allowSpeech: true,
        inConversation: true,
      );
      engine.sink!(decision);
      engine.result.complete(null);
      expect(await next(), {'type': 'session.end', 'reason': 'rest'});
      // No intent is sent before the device confirms that capture stopped.
      socket.add(jsonEncode({'type': 'ping'}));
      expect(await next(), {'type': 'pong'});
      socket.add(jsonEncode({'type': 'stream.stop'}));
      expect(await next(), {'type': 'stream.stopped'});
      final intent = await next();
      expect(intent['type'], 'pet.intent');
      expect(intent['action'], {'name': 'rest'});
      socket.add(
        jsonEncode({
          'type': 'pet.intent_result',
          'version': 2,
          'id': intent['id'],
          'status': 'started',
        }),
      );
      socket.add(jsonEncode({'type': 'ping'}));
      expect(await next(), {'type': 'pong'});
    } finally {
      llm.close();
      await messages.cancel();
      await socket.close();
      client.close(force: true);
      await host.close();
    }
  });

  test('empty turn keeps stream open and restarts VAD', () async {
    final engine = FakeTurnEngine();
    final host = await PetWssHost.start(
      address: InternetAddress.loopbackIPv4,
      port: 0,
      tls: serverTls(),
      identity: identity(),
      engine: engine,
    );
    final client = trustedClient();
    final socket = await WebSocket.connect(
      'wss://127.0.0.1:${host.port}/v1/pet',
      customClient: client,
      headers: {'Authorization': 'Bearer $token'},
    );
    final messages = StreamIterator(socket);
    Future<Map<String, dynamic>> next() async {
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 3)),
        isTrue,
      );
      return jsonDecode(messages.current as String) as Map<String, dynamic>;
    }

    try {
      await next();
      socket.add(
        jsonEncode({
          'type': 'pet.hello',
          'fw_version': '1',
          'protocol_versions': [2],
          'caps': ['speech_v1'],
        }),
      );
      await next();
      socket.add(jsonEncode({'type': 'stream.start'}));
      await next();
      socket.add(Uint8List(1920));
      socket.add(jsonEncode({'type': 'ping'}));
      expect(await next(), {'type': 'pong'});
      engine.result.complete(null);
      for (var i = 0; i < 100 && engine.starts < 2; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      expect(engine.starts, 2);
      socket.add(jsonEncode({'type': 'ping'}));
      expect(await next(), {'type': 'pong'});
    } finally {
      await messages.cancel();
      await socket.close();
      client.close(force: true);
      await host.close();
    }
  });

  test('quiet capture continues past 250 PCM frames', () async {
    final engine = QuietTurnEngine();
    final host = await PetWssHost.start(
      address: InternetAddress.loopbackIPv4,
      port: 0,
      tls: serverTls(),
      identity: identity(),
      engine: engine,
    );
    final client = trustedClient();
    final socket = await WebSocket.connect(
      'wss://127.0.0.1:${host.port}/v1/pet',
      customClient: client,
      headers: {'Authorization': 'Bearer $token'},
    );
    final messages = StreamIterator(socket);
    Future<Map<String, dynamic>> next() async {
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 4)),
        isTrue,
      );
      return jsonDecode(messages.current as String) as Map<String, dynamic>;
    }

    try {
      await next();
      socket.add(
        jsonEncode({
          'type': 'pet.hello',
          'fw_version': '1',
          'protocol_versions': [2],
          'caps': ['speech_v1'],
        }),
      );
      await next();
      socket.add(jsonEncode({'type': 'stream.start'}));
      await next();
      for (var i = 0; i < 260; i++) {
        socket.add(Uint8List(1920));
        await Future<void>.delayed(const Duration(milliseconds: 60));
      }
      socket.add(jsonEncode({'type': 'ping'}));
      Map<String, dynamic> message;
      do {
        message = await next();
        expect(message['type'], isNot('session.end'));
      } while (message['type'] == 'session.heartbeat');
      expect(message['type'], 'pong');
      expect(engine.frames, greaterThan(250));
    } finally {
      await messages.cancel();
      await socket.close();
      client.close(force: true);
      await host.close();
    }
  }, timeout: const Timeout(Duration(seconds: 30)));

  test('failed synthesis after early handoff sends no speech', () async {
    final engine = HandoffEngine();
    final host = await PetWssHost.start(
      address: InternetAddress.loopbackIPv4,
      port: 0,
      tls: serverTls(),
      identity: identity(),
      engine: engine,
    );
    final client = trustedClient();
    final socket = await WebSocket.connect(
      'wss://127.0.0.1:${host.port}/v1/pet',
      customClient: client,
      headers: {'Authorization': 'Bearer $token'},
    );
    final messages = StreamIterator(socket);
    Future<Map<String, dynamic>> next() async {
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 3)),
        isTrue,
      );
      return jsonDecode(messages.current as String) as Map<String, dynamic>;
    }

    try {
      await next();
      socket.add(
        jsonEncode({
          'type': 'pet.hello',
          'fw_version': '1',
          'protocol_versions': [2],
          'caps': ['speech_v1'],
        }),
      );
      await next();
      socket.add(jsonEncode({'type': 'stream.start'}));
      await next();
      socket.add(Uint8List(1920));
      await engine.processingStarted.future.timeout(const Duration(seconds: 3));
      engine.handoff!();
      expect(await next(), {'type': 'session.end', 'reason': 'speech'});
      socket.add(jsonEncode({'type': 'stream.stop'}));
      expect(await next(), {'type': 'stream.stopped'});
      engine.result.completeError(StateError('synthesis failed'));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      socket.add(jsonEncode({'type': 'ping'}));
      expect(await next(), {'type': 'pong'});
    } finally {
      if (!engine.result.isCompleted) engine.result.complete(null);
      await messages.cancel();
      await socket.close();
      client.close(force: true);
      await host.close();
    }
  });

  test('wrong speech id closes connection without sending PCM', () async {
    final engine = FakeTurnEngine();
    final host = await PetWssHost.start(
      address: InternetAddress.loopbackIPv4,
      port: 0,
      tls: serverTls(),
      identity: identity(),
      engine: engine,
    );
    final client = trustedClient();
    final socket = await WebSocket.connect(
      'wss://127.0.0.1:${host.port}/v1/pet',
      customClient: client,
      headers: {'Authorization': 'Bearer $token'},
    );
    final messages = StreamIterator(socket);
    Future<Map<String, dynamic>> next() async {
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 3)),
        isTrue,
      );
      return jsonDecode(messages.current as String) as Map<String, dynamic>;
    }

    try {
      await next();
      socket.add(
        jsonEncode({
          'type': 'pet.hello',
          'fw_version': '1',
          'protocol_versions': [2],
          'caps': ['speech_v1'],
        }),
      );
      await next();
      socket.add(jsonEncode({'type': 'stream.start'}));
      await next();
      socket.add(Uint8List(1920));
      socket.add(jsonEncode({'type': 'ping'}));
      expect(await next(), {'type': 'pong'});
      engine.result.complete(Uint8List(960));
      expect((await next())['type'], 'session.end');
      socket.add(jsonEncode({'type': 'stream.stop'}));
      await next();
      await next();
      socket.add(jsonEncode({'type': 'speech.ready', 'id': 'bad'}));
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 3)),
        isFalse,
      );
    } finally {
      await messages.cancel();
      await socket.close();
      client.close(force: true);
      await host.close();
    }
  });

  test(
    'provider failure keeps capture responsive without preparing speech',
    () async {
      final engine = FakeTurnEngine();
      final host = await PetWssHost.start(
        address: InternetAddress.loopbackIPv4,
        port: 0,
        tls: serverTls(),
        identity: identity(),
        engine: engine,
      );
      final client = trustedClient();
      final socket = await WebSocket.connect(
        'wss://127.0.0.1:${host.port}/v1/pet',
        customClient: client,
        headers: {'Authorization': 'Bearer $token'},
      );
      final messages = StreamIterator(socket);
      Future<Map<String, dynamic>> next() async {
        expect(
          await messages.moveNext().timeout(const Duration(seconds: 3)),
          isTrue,
        );
        return jsonDecode(messages.current as String) as Map<String, dynamic>;
      }

      try {
        await next();
        socket.add(
          jsonEncode({
            'type': 'pet.hello',
            'fw_version': '1',
            'protocol_versions': [2],
            'caps': ['speech_v1'],
          }),
        );
        await next();
        socket.add(jsonEncode({'type': 'stream.start'}));
        await next();
        socket.add(Uint8List(1920));
        socket.add(jsonEncode({'type': 'ping'}));
        expect(await next(), {'type': 'pong'});
        engine.result.completeError(StateError('simulated provider failure'));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        socket.add(jsonEncode({'type': 'ping'}));
        expect(await next(), {'type': 'pong'});
        expect(engine.cancellations, greaterThan(0));
      } finally {
        await messages.cancel();
        await socket.close();
        client.close(force: true);
        await host.close();
      }
    },
  );

  test(
    'disconnect cancels pending turn and late results cannot reach reconnect',
    () async {
      final engine = FakeTurnEngine();
      final host = await PetWssHost.start(
        address: InternetAddress.loopbackIPv4,
        port: 0,
        tls: serverTls(),
        identity: identity(),
        engine: engine,
      );
      final client = trustedClient();
      final url = 'wss://127.0.0.1:${host.port}/v1/pet';
      final socket = await WebSocket.connect(
        url,
        customClient: client,
        headers: {'Authorization': 'Bearer $token'},
      );
      final messages = StreamIterator(socket);
      Future<Map<String, dynamic>> next() async {
        expect(
          await messages.moveNext().timeout(const Duration(seconds: 3)),
          isTrue,
        );
        return jsonDecode(messages.current as String) as Map<String, dynamic>;
      }

      try {
        await next();
        socket.add(
          jsonEncode({
            'type': 'pet.hello',
            'fw_version': '1',
            'protocol_versions': [2],
            'caps': ['speech_v1'],
          }),
        );
        await next();
        socket.add(jsonEncode({'type': 'stream.start'}));
        await next();
        socket.add(Uint8List(1920));
        socket.add(jsonEncode({'type': 'ping'}));
        expect(await next(), {'type': 'pong'});
        await messages.cancel();
        await socket.close();
        for (var i = 0; i < 100 && engine.cancellations == 0; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(engine.cancellations, greaterThan(0));
        engine.result.complete(Uint8List(960));
        final second = await WebSocket.connect(
          url,
          customClient: client,
          headers: {'Authorization': 'Bearer $token'},
        );
        final secondMessages = StreamIterator(second);
        try {
          expect(await secondMessages.moveNext(), isTrue);
          second.add(
            jsonEncode({
              'type': 'pet.hello',
              'fw_version': '1',
              'protocol_versions': [2],
              'caps': ['speech_v1'],
            }),
          );
          expect(await secondMessages.moveNext(), isTrue);
          expect(
            jsonDecode(secondMessages.current as String)['type'],
            'hello.ready',
          );
          second.add(jsonEncode({'type': 'ping'}));
          expect(
            await secondMessages.moveNext().timeout(const Duration(seconds: 3)),
            isTrue,
          );
          expect(jsonDecode(secondMessages.current as String), {
            'type': 'pong',
          });
        } finally {
          await secondMessages.cancel();
          await second.close();
        }
      } finally {
        await socket.close();
        client.close(force: true);
        await host.close();
      }
    },
  );

  test(
    'bounded startup backlog stops capture without producing speech',
    () async {
      final engine = SlowStartEngine();
      final host = await PetWssHost.start(
        address: InternetAddress.loopbackIPv4,
        port: 0,
        tls: serverTls(),
        identity: identity(),
        engine: engine,
      );
      final client = trustedClient();
      final socket = await WebSocket.connect(
        'wss://127.0.0.1:${host.port}/v1/pet',
        customClient: client,
        headers: {'Authorization': 'Bearer $token'},
      );
      final messages = StreamIterator(socket);
      Future<Map<String, dynamic>> next() async {
        expect(
          await messages.moveNext().timeout(const Duration(seconds: 3)),
          isTrue,
        );
        return jsonDecode(messages.current as String) as Map<String, dynamic>;
      }

      try {
        await next();
        socket.add(
          jsonEncode({
            'type': 'pet.hello',
            'fw_version': '1',
            'protocol_versions': [2],
            'caps': ['speech_v1'],
          }),
        );
        await next();
        socket.add(jsonEncode({'type': 'stream.start'}));
        for (var i = 0; i < 17; i++) {
          socket.add(Uint8List(1920));
        }
        expect(await next(), {
          'type': 'session.end',
          'reason': 'processing_busy',
        });
        socket.add(jsonEncode({'type': 'stream.stop'}));
        expect(await next(), {'type': 'stream.stopped'});
        engine.started.complete();
        socket.add(jsonEncode({'type': 'ping'}));
        expect(await next(), {'type': 'pong'});
        expect(engine.frames, 0);
      } finally {
        await messages.cancel();
        await socket.close();
        client.close(force: true);
        await host.close();
      }
    },
  );

  test('revocation terminates an active pet and prevents reconnect', () async {
    final host = await PetWssHost.start(
      address: InternetAddress.loopbackIPv4,
      port: 0,
      tls: serverTls(),
      identity: identity(),
    );
    final client = trustedClient();
    WebSocket? socket;
    try {
      final url = 'wss://127.0.0.1:${host.port}/v1/pet';
      socket = await WebSocket.connect(
        url,
        customClient: client,
        headers: {'Authorization': 'Bearer $token'},
      );
      final messages = StreamIterator(socket);
      expect(await messages.moveNext(), isTrue);
      socket.add(
        jsonEncode({
          'type': 'pet.hello',
          'fw_version': '1',
          'protocol_versions': [2],
          'caps': [],
        }),
      );
      expect(await messages.moveNext(), isTrue);
      expect(host.petConnected, isTrue);
      await host.revoke();
      expect(
        await messages.moveNext().timeout(const Duration(seconds: 3)),
        isFalse,
      );
      expect(host.petConnected, isFalse);
      await expectLater(
        WebSocket.connect(
          url,
          customClient: client,
          headers: {'Authorization': 'Bearer $token'},
        ),
        throwsA(anything),
      );
      await messages.cancel();
    } finally {
      await socket?.close();
      client.close(force: true);
      await host.close();
    }
  });
}

class StreamingFakeEngine
    implements
        PetTurnEngine,
        PetSpeechHandoffSink,
        PetStreamingSpeechSink,
        PetCapabilitySink,
        PetConversationLifecycle {
  late final source = StreamController<Uint8List>(
    onCancel: () {
      if (!sourceCancelled.isCompleted) sourceCancelled.complete();
    },
  );
  final sourceStarted = Completer<void>();
  final sourceCancelled = Completer<void>();
  final playback = Completer<bool>();
  bool enabled = true;
  Set<String> caps = {};
  void Function()? handoff;
  bool Function(SpeechPcmSource)? sink;
  @override
  bool get canListen => true;
  @override
  bool get endCaptureRequested => false;
  @override
  Future<void> startTurn() async {}
  @override
  Future<TurnFrameResult> addFrame(Uint8List frame) async =>
      TurnFrameResult.completed(() async {
        if (enabled &&
            caps.contains('speech_v1') &&
            caps.contains('speech_stream_v1') &&
            (sink?.call(() {
                  if (!sourceStarted.isCompleted) sourceStarted.complete();
                  return source.stream;
                }) ??
                false)) {
          handoff?.call();
          return null;
        }
        return Uint8List(1920);
      });
  @override
  void setSpeechHandoff(void Function()? callback) => handoff = callback;
  @override
  void setStreamingSpeechSink(bool Function(SpeechPcmSource)? callback) =>
      sink = callback;
  @override
  void setCapabilities(Set<String> capabilities) => caps = capabilities;
  @override
  void speechCompleted(bool completed) {
    if (!playback.isCompleted) playback.complete(completed);
  }

  @override
  void resetConversation() {}
  @override
  Future<void> cancelTurn() async {}
  @override
  Future<void> close() async {
    if (!source.isClosed) await source.close();
  }
}

class SlowStartEngine implements PetTurnEngine {
  final started = Completer<void>();
  int frames = 0;
  @override
  bool get canListen => true;
  @override
  Future<void> startTurn() => started.future;
  @override
  Future<TurnFrameResult> addFrame(Uint8List frame) async {
    frames++;
    return const TurnFrameResult.pending();
  }

  @override
  Future<void> cancelTurn() async {}
  @override
  Future<void> close() async {}
}

class QuietTurnEngine implements PetTurnEngine {
  int frames = 0;
  @override
  bool get canListen => true;
  @override
  Future<void> startTurn() async {}
  @override
  Future<TurnFrameResult> addFrame(Uint8List frame) async {
    frames++;
    return const TurnFrameResult.pending();
  }

  @override
  Future<void> cancelTurn() async {}
  @override
  Future<void> close() async {}
}

class HandoffEngine extends FakeTurnEngine implements PetSpeechHandoffSink {
  void Function()? handoff;
  @override
  void setSpeechHandoff(void Function()? callback) => handoff = callback;
}

class ReactionEngine extends FakeTurnEngine implements PetReactionSink {
  void Function(PetDecision)? sink;
  @override
  void setReactionSink(void Function(PetDecision)? value) => sink = value;
}

class FakeTurnEngine implements PetTurnEngine {
  final Completer<Uint8List?> result = Completer<Uint8List?>();
  final processingStarted = Completer<void>();
  int cancellations = 0, starts = 0;
  @override
  bool get canListen => true;
  @override
  Future<void> startTurn() async {
    starts++;
  }

  @override
  Future<TurnFrameResult> addFrame(Uint8List frame) async =>
      TurnFrameResult.completed(() {
        if (!processingStarted.isCompleted) processingStarted.complete();
        return result.future;
      });
  @override
  Future<void> cancelTurn() async {
    cancellations++;
  }

  @override
  Future<void> close() async {}
}
