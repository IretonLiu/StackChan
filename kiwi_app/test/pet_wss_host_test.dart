import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/pet_wss_host.dart';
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
