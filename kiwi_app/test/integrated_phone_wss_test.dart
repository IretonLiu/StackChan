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
    'simulated pet PCM reaches local pipeline and gated WSS speech',
    () async {
      final temp = await Directory.systemTemp.createTemp('kiwi-full-test-');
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
        throw StateError('Could not create test identity');
      }
      final transport = SequenceTransport([
        response('start_conversation', {'text': 'Hello!'}),
        response('speak_reply', {'text': 'Hello again!'}),
      ]);
      var asrCalls = 0, ttsCalls = 0;
      final synthesisGate = Completer<void>();
      final engine = PhoneTurnEngine(
        openVad: () async => FakeVad(),
        asr: LocalAsr(
          modelDirectory: '/unused',
          verifyModels: false,
          runner: (_, _, _) async {
            asrCalls++;
            return asrCalls == 1
                ? "Stacksham let's chat about something."
                : 'How are you?';
          },
        ),
        llm: OpenRouterDecisionClient(
          preset: '@preset/test',
          transport: transport,
        ),
        tts: LocalTts(
          modelDirectory: '/unused',
          speakerId: 27,
          verifyModels: false,
          runner: (_, _, _, _) async {
            ttsCalls++;
            if (ttsCalls == 1) await synthesisGate.future;
            return TtsWaveform(Float32List(480), 24000);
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
        final message = messages.current;
        return message is String ? jsonDecode(message) : message;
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
        expect(asrCalls, 0);
        socket.add(Uint8List(1920));
        expect((await next())['type'], 'session.end');
        socket.add(jsonEncode({'type': 'stream.stop'}));
        expect((await next())['type'], 'stream.stopped');
        // The device has stopped capture before synthesis completes; no
        // prepare/audio may be sent while the synthesized length is unknown.
        socket.add(jsonEncode({'type': 'ping'}));
        expect(await next(), {'type': 'pong'});
        expect(ttsCalls, 1);
        synthesisGate.complete();
        final prepare = await next() as Map<String, dynamic>;
        expect(prepare['type'], 'speech.prepare');
        expect(asrCalls, 1);
        expect(transport.requests.length, 1);
        expect(ttsCalls, 1);
        socket.add(jsonEncode({'type': 'speech.ready', 'id': prepare['id']}));
        expect((await next() as List<int>).length, 960);
        expect(await next(), {'type': 'speech.end', 'id': prepare['id']});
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
        socket.add(jsonEncode({'type': 'stream.stop'}));
        expect((await next())['type'], 'stream.stopped');
        final second = await next() as Map<String, dynamic>;
        expect(second['type'], 'speech.prepare');
        final history = transport.requests[1]['messages'] as List;
        expect(history.length, 4);
        expect(history[1]['content'], "Stacksham let's chat about something.");
        expect(history[2]['content'], 'Hello!');
        socket.add(jsonEncode({'type': 'speech.ready', 'id': second['id']}));
        expect((await next() as List<int>).length, 960);
        expect(await next(), {'type': 'speech.end', 'id': second['id']});
        socket.add(
          jsonEncode({
            'type': 'speech.done',
            'id': second['id'],
            'status': 'completed',
          }),
        );
      } finally {
        if (!synthesisGate.isCompleted) synthesisGate.complete();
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
