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

import 'phone_turn_engine_test.dart' show FakeVad, SequenceTransport, response;

void main() {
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
        expect(started.isCompleted, isFalse);
        socket.add(jsonEncode({'type': 'speech.ready', 'id': prepare['id']}));
        await started.future.timeout(const Duration(seconds: 3));
        chunks.add(TtsWaveform(Float32List(500), 24000));
        expect((await next() as List<int>).length, 960);
        chunks.add(TtsWaveform(Float32List(500), 24000));
        unawaited(chunks.close());
        expect((await next() as List<int>).length, 960);
        expect((await next() as List<int>).length, 80);
        expect(await next(), {
          'type': 'speech.stream.end',
          'id': prepare['id'],
          'samples': 1000,
        });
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
