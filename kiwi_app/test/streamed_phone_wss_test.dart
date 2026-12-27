import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/local_asr.dart';
import 'package:kiwi_companion/pet_backend/local_tts.dart';
import 'package:kiwi_companion/pet_backend/openrouter.dart';
import 'package:kiwi_companion/pet_backend/pet_wss_host.dart';
import 'package:kiwi_companion/pet_backend/phone_turn_engine.dart';

import 'phone_turn_engine_test.dart'
    show
        ControlledSpeechStreamTransport,
        ControlledTransport,
        FakeVad,
        SequenceTransport,
        response;

void main() {
  test(
    'validated sleep action is delivered after streamed speech completes',
    () async {
      final temp = await Directory.systemTemp.createTemp('kiwi-parallel-wss-');
      final cert = '${temp.path}/cert.pem', key = '${temp.path}/key.pem';
      final generated = await Process.run('openssl', [
        'req',
        '-x509',
        '-newkey',
        'rsa:2048',
        '-nodes',
        '-keyout',
        key,
        '-out',
        cert,
        '-days',
        '1',
        '-subj',
        '/CN=127.0.0.1',
        '-addext',
        'subjectAltName=IP:127.0.0.1',
      ]);
      if (generated.exitCode != 0) throw StateError('Cannot create identity');
      final action = ControlledTransport();
      final speech = ControlledSpeechStreamTransport();
      final chunks = StreamController<TtsWaveform>();
      final engine = PhoneTurnEngine(
        openVad: () async => FakeVad(),
        asr: LocalAsr(
          modelDirectory: '/unused',
          verifyModels: false,
          runner: (_, _, _) async => "let's chat",
        ),
        tts: LocalTts(
          modelDirectory: '/unused',
          speakerId: 27,
          verifyModels: false,
          robotStrength: 0,
          runner: (_, _, _, _) async => TtsWaveform(Float32List(480), 24000),
          streamRunner: (_, _, _, _) => chunks.stream,
        ),
        llm: OpenRouterDecisionClient(
          preset: '@preset/test',
          transport: action,
        ),
        speechLlm: OpenRouterSpeechClient(
          preset: '@preset/test',
          streamTransport: speech,
        ),
        readApiKey: () async => 'test-key',
        allowRest: true,
      );
      const token = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
      final host = await PetWssHost.start(
        address: InternetAddress.loopbackIPv4,
        port: 0,
        tls: SecurityContext()
          ..useCertificateChain(cert)
          ..usePrivateKey(key),
        identity: PetIdentity(
          deviceId: 'pet-test',
          tokenSha256: sha256.convert(utf8.encode(token)).bytes,
        ),
        engine: engine,
        streamStartupBufferMillis: 0,
      );
      final client = HttpClient(
        context: SecurityContext(withTrustedRoots: false)
          ..setTrustedCertificates(cert),
      );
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
            'caps': ['speech_v1', 'speech_stream_v1', 'rest'],
          }),
        );
        expect((await next())['type'], 'hello.ready');
        socket.add(jsonEncode({'type': 'stream.start'}));
        expect((await next())['type'], 'stream.ready');
        socket.add(Uint8List(1920));
        socket.add(Uint8List(1920));
        for (var i = 0; i < 100 && action.request == null; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        expect(action.request, isNotNull);
        expect(speech.request, isNull);
        action.responseCompleter.complete(
          Uint8List.fromList(utf8.encode(response('enter_rest', {}))),
        );
        for (var i = 0; i < 100 && speech.request == null; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        expect(speech.request, isNotNull);
        speech.sendReply('Goodbye');
        expect(await next(), {'type': 'session.end', 'reason': 'speech'});
        socket.add(jsonEncode({'type': 'stream.stop'}));
        expect((await next())['type'], 'stream.stopped');
        final prepare = await next() as Map<String, dynamic>;
        expect(prepare['type'], 'speech.stream.prepare');
        socket.add(jsonEncode({'type': 'speech.ready', 'id': prepare['id']}));
        chunks.add(TtsWaveform(Float32List(500), 24000));
        unawaited(chunks.close());
        while (true) {
          final item = await next();
          if (item is List<int>) continue;
          expect(item['type'], 'speech.stream.end');
          break;
        }
        socket.add(jsonEncode({'type': 'ping'}));
        expect(await next(), {'type': 'pong'});
        socket.add(
          jsonEncode({
            'type': 'speech.done',
            'id': prepare['id'],
            'status': 'completed',
          }),
        );
        final intent = await next() as Map<String, dynamic>;
        expect(intent['type'], 'pet.intent');
        expect(intent['action'], {'name': 'rest'});
      } finally {
        await messages.cancel();
        await socket.close();
        client.close(force: true);
        await host.close();
        await engine.close();
        await temp.delete(recursive: true);
      }
    },
  );

  test(
    'validated turn streams over WSS only after capture stops and ready',
    () async {
      final temp = await Directory.systemTemp.createTemp('kiwi-stream-wss-');
      final cert = '${temp.path}/cert.pem', key = '${temp.path}/key.pem';
      final generated = await Process.run('openssl', [
        'req',
        '-x509',
        '-newkey',
        'rsa:2048',
        '-nodes',
        '-keyout',
        key,
        '-out',
        cert,
        '-days',
        '1',
        '-subj',
        '/CN=127.0.0.1',
        '-addext',
        'subjectAltName=IP:127.0.0.1',
      ]);
      if (generated.exitCode != 0) {
        throw StateError('Cannot create test identity');
      }
      final transport = SequenceTransport([
        response('start_conversation', {'text': 'Hello there. What next?'}),
        response('speak_reply', {'text': 'Another reply.'}),
      ]);
      final chunks = StreamController<TtsWaveform>();
      final started = Completer<void>();
      var asrCalls = 0, wholeCalls = 0, streamCalls = 0;
      final engine = PhoneTurnEngine(
        openVad: () async => FakeVad(),
        asr: LocalAsr(
          modelDirectory: '/unused',
          verifyModels: false,
          runner: (_, _, _) async =>
              ++asrCalls == 1 ? "let's chat" : 'How are you?',
        ),
        llm: OpenRouterDecisionClient(
          preset: '@preset/test',
          transport: transport,
        ),
        tts: LocalTts(
          modelDirectory: '/unused',
          speakerId: 27,
          verifyModels: false,
          robotStrength: 0,
          runner: (_, _, _, _) async {
            wholeCalls++;
            return TtsWaveform(Float32List(480), 24000);
          },
          streamRunner: (_, _, _, _) {
            streamCalls++;
            if (!started.isCompleted) started.complete();
            return chunks.stream;
          },
        ),
        readApiKey: () async => 'test-key',
      );
      const token = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
      final host = await PetWssHost.start(
        address: InternetAddress.loopbackIPv4,
        port: 0,
        tls: SecurityContext()
          ..useCertificateChain(cert)
          ..usePrivateKey(key),
        identity: PetIdentity(
          deviceId: 'pet-test',
          tokenSha256: sha256.convert(utf8.encode(token)).bytes,
        ),
        engine: engine,
      );
      final client = HttpClient(
        context: SecurityContext(withTrustedRoots: false)
          ..setTrustedCertificates(cert),
      );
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
        socket.add(Uint8List(1920));
        expect(await next(), {'type': 'session.end', 'reason': 'speech'});
        expect(started.isCompleted, isFalse);
        socket.add(jsonEncode({'type': 'stream.stop'}));
        expect((await next())['type'], 'stream.stopped');
        final prepare = await next() as Map<String, dynamic>;
        expect(prepare['type'], 'speech.stream.prepare');
        // Synthesis begins during handoff; no PCM is sent before readiness.
        expect(started.isCompleted, isTrue);
        chunks.add(TtsWaveform(Float32List(500), 24000));
        // Even queued PCM cannot precede the matching readiness message.
        socket.add(jsonEncode({'type': 'ping'}));
        expect(await next(), {'type': 'pong'});
        socket.add(jsonEncode({'type': 'speech.ready', 'id': prepare['id']}));
        await started.future.timeout(const Duration(seconds: 3));
        final first = await next() as List<int>;
        expect(first.length, 960);
        var receivedBytes = first.length;
        chunks.add(TtsWaveform(Float32List(500), 24000));
        unawaited(chunks.close());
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
          // A short gap during initial prefill must not insert silence.
          expect(receivedBytes, 2000);
          break;
        }
        socket.add(
          jsonEncode({
            'type': 'speech.done',
            'id': prepare['id'],
            'status': 'completed',
          }),
        );
        socket.add(jsonEncode({'type': 'stream.start'}));
        expect((await next())['type'], 'stream.ready');
        socket.add(Uint8List(1920));
        socket.add(Uint8List(1920));
        expect((await next())['type'], 'session.end');
        final history = transport.requests[1]['messages'] as List;
        expect(history.length, 4);
        expect(history[1]['content'], "let's chat");
        expect(history[2]['content'], 'Hello there. What next?');
        expect(streamCalls, 1);
        expect(wholeCalls, 0);
      } finally {
        await messages.cancel();
        await socket.close();
        client.close(force: true);
        await host.close();
        await engine.close();
        await temp.delete(recursive: true);
      }
    },
  );
}
