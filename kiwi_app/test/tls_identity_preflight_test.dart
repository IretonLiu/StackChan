import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:kiwi_companion/pet_backend/tls_identity_preflight.dart';
import 'package:kiwi_companion/pet_backend/backend_service.dart';
import 'package:kiwi_companion/pet_backend/secret_store.dart';
import 'package:kiwi_companion/phone_backend_panel.dart';

void main() {
  late Directory directory;
  late String cert, key, otherCert, otherKey;
  Future<void> makeCertificate(
    String certificate,
    String privateKey,
    String hostname,
  ) async {
    final result = await Process.run('openssl', [
      'req',
      '-x509',
      '-newkey',
      'rsa:2048',
      '-nodes',
      '-keyout',
      privateKey,
      '-out',
      certificate,
      '-days',
      '1',
      '-subj',
      '/CN=$hostname',
      '-addext',
      'subjectAltName=DNS:$hostname',
    ]);
    if (result.exitCode != 0) {
      throw StateError('Could not create test certificates.');
    }
  }

  SecurityContext contextWith(String certificate, String privateKey) =>
      SecurityContext()
        ..useCertificateChain(certificate)
        ..usePrivateKey(privateKey);

  setUpAll(() async {
    directory = await Directory.systemTemp.createTemp('kiwi-tls-identity-');
    cert = '${directory.path}/cert.pem';
    key = '${directory.path}/key.pem';
    otherCert = '${directory.path}/other.pem';
    otherKey = '${directory.path}/other-key.pem';
    await makeCertificate(cert, key, 'phone.kiwi.test');
    await makeCertificate(otherCert, otherKey, 'other.kiwi.test');
  });
  tearDownAll(() async => directory.delete(recursive: true));

  test(
    'accepts matching trusted certificate, private key and hostname',
    () async {
      await verifyPhoneTlsIdentity(
        serverContext: contextWith(cert, key),
        trustedCaPath: cert,
        expectedHostname: 'phone.kiwi.test',
      );
    },
  );
  test('rejects the wrong hostname and an untrusted CA', () async {
    await expectLater(
      verifyPhoneTlsIdentity(
        serverContext: contextWith(cert, key),
        trustedCaPath: cert,
        expectedHostname: 'wrong.kiwi.test',
      ),
      throwsFormatException,
    );
    await expectLater(
      verifyPhoneTlsIdentity(
        serverContext: contextWith(cert, key),
        trustedCaPath: otherCert,
        expectedHostname: 'phone.kiwi.test',
      ),
      throwsFormatException,
    );
  });
  test('rejects malformed names and absent trust roots', () async {
    final tls = contextWith(cert, key);
    for (final name in [
      '',
      '*.kiwi.test',
      'https://phone.kiwi.test',
      'bad name',
      'phone.kiwi.test.',
    ]) {
      await expectLater(
        verifyPhoneTlsIdentity(
          serverContext: tls,
          trustedCaPath: cert,
          expectedHostname: name,
        ),
        throwsFormatException,
      );
    }
    await expectLater(
      verifyPhoneTlsIdentity(
        serverContext: tls,
        trustedCaPath: '${directory.path}/missing',
        expectedHostname: 'phone.kiwi.test',
      ),
      throwsFormatException,
    );
  });
  test('dynamic discovery rejects an IP certificate identity before reading credentials', () async {
    final store = _TrackingStore();
    final backend = PhoneBackend(
      vault: OpenRouterKeyVault(store),
      dynamicDiscovery: true,
      settings: BackendSettings(
        listenAddress: '192.168.0.5',
        serverHostname: '192.168.0.5',
        trustedCaPath: cert,
        port: 8443,
        certificatePath: cert,
        privateKeyPath: key,
        petDeviceId: 'pet-test',
        petToken: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        asrDirectory: '/unused',
        vadModelPath: '/unused',
        vadSha256: '0' * 64,
        ttsDirectory: '/unused',
        openRouterPreset: '@preset/test',
      ),
    );
    await backend.start();
    expect(backend.running, isFalse);
    expect(backend.error, contains('stable DNS certificate identity'));
    expect(store.reads, 0);
    await backend.stop();
  });

  test(
    'backend refuses a hostname mismatch before reading credentials',
    () async {
      final store = _TrackingStore();
      final backend = PhoneBackend(
        vault: OpenRouterKeyVault(store),
        settings: BackendSettings(
          listenAddress: '127.0.0.1',
          serverHostname: 'wrong.kiwi.test',
          trustedCaPath: cert,
          port: 8443,
          certificatePath: cert,
          privateKeyPath: key,
          petDeviceId: 'pet-test',
          petToken: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
          asrDirectory: '/unused',
          vadModelPath: '/unused',
          vadSha256: '0' * 64,
          ttsDirectory: '/unused',
          openRouterPreset: '@preset/test',
        ),
      );
      await backend.start();
      expect(backend.running, isFalse);
      expect(backend.error, contains('TLS identity'));
      expect(store.reads, 0);
      await backend.stop();
    },
  );

  test(
    'backend refuses an untrusted CA before reading credentials',
    () async {
      final store = _TrackingStore();
      final backend = PhoneBackend(
        vault: OpenRouterKeyVault(store),
        settings: BackendSettings(
          listenAddress: '127.0.0.1',
          serverHostname: 'phone.kiwi.test',
          trustedCaPath: otherCert,
          port: 8443,
          certificatePath: cert,
          privateKeyPath: key,
          petDeviceId: 'pet-test',
          petToken: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
          asrDirectory: '/unused',
          vadModelPath: '/unused',
          vadSha256: '0' * 64,
          ttsDirectory: '/unused',
          openRouterPreset: '@preset/test',
        ),
      );
      await backend.start();
      expect(backend.running, isFalse);
      expect(backend.error, contains('TLS identity'));
      expect(store.reads, 0);
      await backend.stop();
    },
  );

  test(
    'failed TLS setup leaves previously saved configuration untouched',
    () async {
      final store = _TrackingStore();
      BackendSettings configuration(String host) => BackendSettings(
        listenAddress: '127.0.0.1',
        serverHostname: host,
        trustedCaPath: cert,
        port: 8443,
        certificatePath: cert,
        privateKeyPath: key,
        petDeviceId: 'pet-test',
        petToken: 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA',
        asrDirectory: '/unused',
        vadModelPath: '/unused',
        vadSha256: '0' * 64,
        ttsDirectory: '/unused',
        openRouterPreset: '@preset/test',
      );
      await BackendConfigStore(store).save(configuration('phone.kiwi.test'));
      await OpenRouterKeyVault(store).save('test-key-123');
      final original = store.values['kiwi_backend_config_v1'];
      final controller = PhoneBackendController(secretStore: store);
      await controller.start(configuration('wrong.kiwi.test'), '');
      expect(controller.backend!.running, isFalse);
      expect(store.values['kiwi_backend_config_v1'], original);
      controller.dispose();
    },
  );

  test('rejects a certificate and key that do not match', () async {
    await expectLater(() async {
      final tls = contextWith(cert, otherKey);
      await verifyPhoneTlsIdentity(
        serverContext: tls,
        trustedCaPath: cert,
        expectedHostname: 'phone.kiwi.test',
      );
    }(), throwsA(anything));
  });
}

class _TrackingStore implements SecretStore {
  int reads = 0;
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async {
    reads++;
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}
