import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/main.dart';
import 'package:kiwi_companion/pet_backend/backend_service.dart';
import 'package:kiwi_companion/pet_backend/secret_store.dart';
import 'package:kiwi_companion/phone_backend_panel.dart';

class MemoryStore implements SecretStore {
  final values = <String, String>{};
  Completer<void>? writeGate;
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    final gate = writeGate;
    if (gate != null) {
      writeGate = null;
      await gate.future;
    }
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

const settings = BackendSettings(
  listenAddress: '127.0.0.1',
  serverHostname: '127.0.0.1',
  trustedCaPath: '/test/ca.pem',
  port: 8443,
  certificatePath: '/test/cert.pem',
  privateKeyPath: '/test/key.pem',
  petDeviceId: 'test-pet',
  petToken: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
  asrDirectory: '/test/asr',
  vadModelPath: '/test/vad',
  vadSha256: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
  ttsDirectory: '/test/tts',
  openRouterPreset: '@preset/test',
);

class RecordingController extends PhoneBackendController {
  RecordingController(SecretStore store) : super(secretStore: store);
  int starts = 0;
  BackendSettings? startedWith;
  @override
  Future<void> start(BackendSettings settings, String apiKey) async {
    starts++;
    startedWith = settings;
    expect(apiKey, isEmpty);
  }
}

class DelayedReadStore extends MemoryStore {
  final gate = Completer<void>();
  @override
  Future<String?> read(String key) async {
    await gate.future;
    return super.read(key);
  }
}

class ConnectedStatus implements PhoneBackendStatus {
  @override
  bool get running => true;
  @override
  bool get petConnected => true;
  @override
  bool get busy => false;
  @override
  String get deviceState => 'awake';
  @override
  String get activity => 'connected';
  @override
  String? get error => null;
  @override
  int? get port => 8443;
  @override
  DateTime? get stateReceivedAt => DateTime.utc(2026);
}

void main() {
  test('protected configuration can be saved and reloaded', () async {
    final store = MemoryStore();
    final config = BackendConfigStore(store);
    await config.save(settings);
    final loaded = (await config.load())!;
    expect(loaded.petDeviceId, settings.petDeviceId);
    expect(loaded.petToken, settings.petToken);
    expect(loaded.endpoint, 'wss://127.0.0.1:8443/v1/pet');
    await config.clear();
    expect(await config.load(), isNull);
  });

  test(
    'legacy configuration is retained but requires a CA before restart',
    () async {
      final store = MemoryStore();
      final config = BackendConfigStore(store);
      await config.save(settings);
      final existing = jsonDecode(
        store.values['kiwi_backend_config_v1']!,
      ) as Map<String, dynamic>;
      existing.remove('server_hostname');
      existing.remove('trusted_ca_path');
      store.values['kiwi_backend_config_v1'] = jsonEncode(existing);
      final loaded = (await config.load())!;
      expect(loaded.petToken, settings.petToken);
      expect(loaded.serverHostname, settings.listenAddress);
      expect(loaded.trustedCaPath, isEmpty);
      await expectLater(config.save(loaded), throwsFormatException);
      expect(store.values['kiwi_backend_config_v1'], jsonEncode(existing));
    },
  );

  test('automatic startup uses only a saved configuration', () async {
    final store = MemoryStore();
    final controller = RecordingController(store);
    await controller.startSaved();
    expect(controller.starts, 0);
    await BackendConfigStore(store).save(settings);
    await controller.startSaved();
    expect(controller.starts, 1);
    expect(controller.startedWith!.petDeviceId, settings.petDeviceId);
    controller.dispose();
  });

  test('backgrounding while loading prevents automatic startup', () async {
    final store = DelayedReadStore();
    await BackendConfigStore(store).save(settings);
    final controller = RecordingController(store);
    final pending = controller.startSaved();
    await controller.stop();
    store.gate.complete();
    await pending;
    expect(controller.starts, 0);
    controller.dispose();
  });

  test('stopping during startup prevents backend creation', () async {
    final store = MemoryStore();
    final gate = Completer<void>();
    store.writeGate = gate;
    final controller = PhoneBackendController(secretStore: store);
    final start = controller.start(settings, 'test-key-123');
    await controller.stop();
    gate.complete();
    await start;
    expect(controller.backend, isNull);
    expect(controller.working, isFalse);
    controller.dispose();
  });

  testWidgets(
    'home reflects verified connection rather than decorative animation',
    (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: PetHome(backend: ConnectedStatus()),
            ),
          ),
        ),
      );
      expect(find.text('CONNECTED'), findsOneWidget);
      expect(find.text('PHONE  /  WSS'), findsOneWidget);
      expect(find.text('STATUS UNKNOWN'), findsNothing);
    },
  );
}
