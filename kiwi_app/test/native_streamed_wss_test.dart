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

import 'phone_turn_engine_test.dart' show FakeVad, FakeTransport, response;

void main() {
  final model = Platform.environment['KIWI_TEST_TTS_INT8_MODEL'];
  test(
    'native Kokoro chunks traverse negotiated WSS stream',
    () async {
      final temp = await Directory.systemTemp.createTemp('kiwi-native-stream-');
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
      final tts = LocalTts(
        modelDirectory: model!,
        speakerId: 27,
        modelFile: 'model.int8.onnx',
        threads: 2,
        // Exercise the explicit unsplit rollback even on slower host CPUs.
        splitStreamingClauses: false,
      );
      await tts.prepare();
      final engine = PhoneTurnEngine(
        openVad: () async => FakeVad(),
        asr: LocalAsr(
          modelDirectory: '/unused',
          verifyModels: false,
          runner: (_, _, _) async => "let's chat",
        ),
        llm: OpenRouterDecisionClient(
          preset: '@preset/test',
          transport: FakeTransport(
            response('start_conversation', {
              'text': 'It looks lovely today, what have you been up to?',
            }),
          ),
        ),
        tts: tts,
        readApiKey: () async => 'fixture-key',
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
        while (true) {
          expect(
            await messages.moveNext().timeout(const Duration(seconds: 45)),
            isTrue,
          );
          final raw = messages.current;
          final value = raw is String ? jsonDecode(raw) : raw;
          if (value is Map && value['type'] == 'session.heartbeat') continue;
          return value;
        }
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
        socket.add(jsonEncode({'type': 'stream.stop'}));
        expect((await next())['type'], 'stream.stopped');
        final prepare = await next() as Map<String, dynamic>;
        expect(prepare['type'], 'speech.stream.prepare');
        socket.add(jsonEncode({'type': 'speech.ready', 'id': prepare['id']}));
        var bytes = 0, frames = 0, sawShort = false;
        while (true) {
          final item = await next();
          if (item is List<int>) {
            expect(sawShort, isFalse);
            expect(item.length, inInclusiveRange(2, 960));
            expect(item.length.isEven, isTrue);
            sawShort = item.length < 960;
            bytes += item.length;
            frames++;
            continue;
          }
          expect(item, {
            'type': 'speech.stream.end',
            'id': prepare['id'],
            'samples': bytes ~/ 2,
          });
          break;
        }
        expect(frames, greaterThan(0));
        expect(bytes, greaterThan(4800));
        socket.add(
          jsonEncode({
            'type': 'speech.done',
            'id': prepare['id'],
            'status': 'completed',
          }),
        );
      } finally {
        await messages.cancel();
        await socket.close();
        client.close(force: true);
        await host.close();
        await engine.close();
        await temp.delete(recursive: true);
      }
    },
    skip: model == null,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
