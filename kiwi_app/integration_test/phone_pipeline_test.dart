import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:kiwi_companion/pet_backend/local_asr.dart';
import 'package:kiwi_companion/pet_backend/local_tts.dart';
import 'package:kiwi_companion/pet_backend/local_vad.dart';
import 'package:kiwi_companion/pet_backend/openrouter.dart';
import 'package:kiwi_companion/pet_backend/pet_wss_host.dart';
import 'package:kiwi_companion/pet_backend/phone_turn_engine.dart';

class _SyntheticTransport implements DecisionTransport {
  int calls = 0;
  @override
  Future<Uint8List> post(String key, Uint8List body) async {
    calls++;
    return Uint8List.fromList(
      utf8.encode(
        jsonEncode({
          'choices': [
            {
              'finish_reason': 'tool_calls',
              'message': {
                'content': null,
                'tool_calls': [
                  {
                    'type': 'function',
                    'function': {
                      'name': 'start_conversation',
                      'arguments': jsonEncode({'text': 'Hello there.'}),
                    },
                  },
                ],
              },
            },
          ],
        }),
      ),
    );
  }

  @override
  void cancel() {}
  @override
  void close() {}
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  testWidgets('Android fixture traverses native VAD, ASR and TTS through WSS', (
    tester,
  ) async {
    const root = String.fromEnvironment('KIWI_AUDIO_TEST_ROOT');
    const modelFile = String.fromEnvironment(
      'KIWI_TTS_MODEL_FILE',
      defaultValue: 'model.onnx',
    );
    if (!Platform.isAndroid || root.isEmpty) {
      throw StateError(
        'Use tools/test_android_audio.sh with KIWI_ANDROID_FULL_PIPELINE=1.',
      );
    }
    final cert = '$root/cert.pem', key = '$root/key.pem';
    final fixture = await File('$root/sample.pcm').readAsBytes();
    final transport = _SyntheticTransport();
    final engine = PhoneTurnEngine(
      openVad: () => LocalVad.start(
        modelPath: '$root/silero_vad.onnx',
        expectedSha256:
            '9e2449e1087496d8d4caba907f23e0bd3f78d91fa552479bb9c23ac09cbb1fd6',
      ),
      asr: LocalAsr(modelDirectory: '$root/asr'),
      llm: OpenRouterDecisionClient(
        preset: '@preset/test',
        transport: transport,
      ),
      tts: LocalTts(
        modelDirectory: '$root/tts',
        speakerId: 27,
        modelFile: modelFile,
      ),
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
    var sending = true;
    Future<dynamic> next() async {
      while (true) {
        expect(
          await messages.moveNext().timeout(const Duration(seconds: 75)),
          isTrue,
        );
        final raw = messages.current;
        final message = raw is String ? jsonDecode(raw) : raw;
        if (message is Map && message['type'] == 'session.heartbeat') {
          continue;
        }
        return message;
      }
    }

    try {
      expect((await next())['type'], 'hello.ack');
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
      final sendFrames = () async {
        for (
          var offset = 0;
          offset < fixture.length + 64000 && sending;
          offset += 1920
        ) {
          final frame = Uint8List(1920);
          if (offset < fixture.length) {
            final end = (offset + 1920).clamp(0, fixture.length);
            frame.setRange(0, end - offset, fixture.sublist(offset, end));
          }
          socket.add(frame);
          await Future<void>.delayed(const Duration(milliseconds: 60));
        }
      }();
      final stop = await next();
      sending = false;
      await sendFrames;
      expect(stop, {'type': 'session.end', 'reason': 'speech'});
      socket.add(jsonEncode({'type': 'stream.stop'}));
      expect((await next())['type'], 'stream.stopped');
      final prepare = await next() as Map<String, dynamic>;
      expect(prepare['type'], 'speech.prepare');
      expect(transport.calls, 1);
      socket.add(jsonEncode({'type': 'speech.ready', 'id': prepare['id']}));
      var bytes = 0;
      while (true) {
        final item = await next();
        if (item is List<int>) {
          bytes += item.length;
          continue;
        }
        expect(item, {'type': 'speech.end', 'id': prepare['id']});
        break;
      }
      expect(bytes, prepare['samples'] * 2);
      expect(bytes, greaterThan(0));
      // Public fixture only. No transcript, audio or key is printed.
      // ignore: avoid_print
      print('ANDROID PIPELINE ASSERTIONS PASSED pcm_bytes=$bytes');
      socket.add(
        jsonEncode({
          'type': 'speech.done',
          'id': prepare['id'],
          'status': 'completed',
        }),
      );
    } finally {
      sending = false;
      await messages.cancel();
      await socket.close();
      client.close(force: true);
      await host.close();
      await engine.close();
    }
  }, timeout: const Timeout(Duration(minutes: 3)));
}
