import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'dart:convert';

import 'local_asr.dart';
import 'local_tts.dart';
import 'local_vad.dart';
import 'openrouter.dart';
import 'pet_wss_host.dart';
import 'phone_turn_engine.dart';
import 'secret_store.dart';
import 'tls_identity_preflight.dart';
import 'verified_models.dart';

/// Owns the single Android-hosted Kiwi endpoint and its local models. The UI
/// only observes status; audio, transcripts and prompts stay out of it.
class PhoneBackend implements PhoneBackendStatus {
  PhoneBackend({required this.vault, required this.settings, this.onChanged});

  final OpenRouterKeyVault vault;
  final BackendSettings settings;
  final void Function()? onChanged;

  PetWssHost? _host;
  PhoneTurnEngine? _engine;
  String _activity = 'stopped';
  String? _error;
  bool _busy = false;
  int _generation = 0;

  @override
  bool get running => _host?.running ?? false;
  @override
  bool get petConnected => _host?.petConnected ?? false;
  @override
  String get deviceState => _host?.lastDeviceState ?? 'unknown';
  @override
  DateTime? get stateReceivedAt => _host?.stateReceivedAt;
  @override
  String get activity => _activity;
  @override
  String? get error => _error;
  @override
  bool get busy => _busy;
  bool get hasInFlight => _engine?.hasInFlight ?? false;
  @override
  int? get port => _host?.port;

  void _change(String activity) {
    _activity = activity;
    onChanged?.call();
  }

  Future<void> start() async {
    if (_busy || running) return;
    _busy = true;
    final generation = ++_generation;
    _error = null;
    onChanged?.call();
    void checkCancelled() {
      if (generation != _generation) throw const _StartCancelled();
    }

    PetWssHost? host;
    PhoneTurnEngine? engine;
    try {
      final address = InternetAddress.tryParse(settings.listenAddress);
      if (address == null) {
        throw const FormatException('Enter the phone’s private IPv4 address.');
      }
      final tls = SecurityContext()
        ..useCertificateChain(settings.certificatePath)
        ..usePrivateKey(settings.privateKeyPath);
      await verifyPhoneTlsIdentity(
        serverContext: tls,
        trustedCaPath: settings.trustedCaPath,
        expectedHostname: settings.serverHostname,
      );
      checkCancelled();
      // Fail before binding if the credential or models are missing.
      if (!RegExp(r'^[A-Za-z0-9_-]{32,128}$').hasMatch(settings.petToken)) {
        throw const FormatException('Invalid pet token.');
      }
      await vault.read();
      checkCancelled();
      await verifyModelFiles(settings.asrDirectory, zipformerModelHashes);
      await verifyModelFiles(
        settings.ttsDirectory,
        settings.ttsModelFile == 'model.onnx'
            ? kokoroModelHashes
            : kokoroInt8ModelHashes,
      );

      checkCancelled();
      final vad = await LocalVad.start(
        modelPath: settings.vadModelPath,
        expectedSha256: settings.vadSha256,
      );
      await vad.close();
      checkCancelled();
      final llm = OpenRouterDecisionClient(preset: settings.openRouterPreset);
      final tts = LocalTts(
        modelDirectory: settings.ttsDirectory,
        speakerId: settings.speakerId,
        modelFile: settings.ttsModelFile,
      );
      engine = PhoneTurnEngine(
        openVad: () => LocalVad.start(
          modelPath: settings.vadModelPath,
          expectedSha256: settings.vadSha256,
        ),
        asr: LocalAsr(modelDirectory: settings.asrDirectory),
        tts: tts,
        llm: llm,
        readApiKey: vault.read,
      );
      _engine = engine;
      // Pay model-load cost during foreground startup, not the first reply.
      // No audio is generated or delivered during preparation.
      await tts.prepare();
      checkCancelled();
      final tokenDigest = sha256.convert(utf8.encode(settings.petToken)).bytes;
      host = await PetWssHost.start(
        address: address,
        port: settings.port,
        tls: tls,
        identity: PetIdentity(
          deviceId: settings.petDeviceId,
          tokenSha256: tokenDigest,
        ),
        engine: engine,
        onActivity: (event) {
          if (event == 'idle') {
            _change(petConnected ? 'connected' : 'waiting');
          } else if (event == 'state') {
            onChanged?.call();
          } else {
            _change(event);
          }
        },
      );
      checkCancelled();
    } on Object catch (exception) {
      await host?.close();
      await engine?.close();
      _error = exception is _StartCancelled ? null : _describe(exception);
      _activity = 'stopped';
      _busy = false;
      onChanged?.call();
      return;
    }
    _engine = engine;
    _host = host;
    _busy = false;
    _change('waiting');
  }

  Future<void> stop() async {
    _generation++;
    if (_busy) return;
    _busy = true;
    onChanged?.call();
    await _host?.close();
    _host = null;
    await _engine?.close();
    _busy = false;
    _activity = 'stopped';
    onChanged?.call();
  }

  Future<void> revokePet() async {
    await _host?.revoke();
    await stop();
  }

  static String _describe(Object exception) {
    if (exception is FormatException) return exception.message;
    if (exception is FileSystemException) {
      return 'Cannot read ${exception.path ?? 'a configured file'}.';
    }
    if (exception is StateError) return exception.message;
    if (exception is SocketException) {
      return 'Cannot bind the endpoint: ${exception.osError?.message ?? 'address unavailable'}.';
    }
    return 'Could not start the phone backend (${exception.runtimeType}).';
  }
}

abstract interface class PhoneBackendStatus {
  bool get running;
  bool get petConnected;
  bool get busy;
  String get deviceState;
  String get activity;
  String? get error;
  int? get port;
  DateTime? get stateReceivedAt;
}

class BackendSettings {
  const BackendSettings({
    required this.listenAddress,
    required this.serverHostname,
    required this.trustedCaPath,
    required this.port,
    required this.certificatePath,
    required this.privateKeyPath,
    required this.petDeviceId,
    required this.petToken,
    required this.asrDirectory,
    required this.vadModelPath,
    required this.vadSha256,
    required this.ttsDirectory,
    required this.openRouterPreset,
    this.ttsModelFile = 'model.int8.onnx',
    this.speakerId = 27,
  });

  final String listenAddress, serverHostname, trustedCaPath;
  final String certificatePath, privateKeyPath;
  final int port;
  final String petDeviceId, petToken;
  final String asrDirectory, vadModelPath, vadSha256, ttsDirectory;
  final String openRouterPreset, ttsModelFile;
  final int speakerId;

  String get endpoint => 'wss://$serverHostname:$port/v1/pet';
}

class _StartCancelled implements Exception {
  const _StartCancelled();
}

/// Stores experimental configuration, including the pet token, via SecretStore.
class BackendConfigStore {
  BackendConfigStore(this.secretStore);
  final SecretStore secretStore;
  static const _configKey = 'kiwi_backend_config_v1';
  static const _keys = [
    'listen_address',
    'port',
    'certificate_path',
    'private_key_path',
    'pet_device_id',
    'pet_token',
    'asr_directory',
    'vad_model_path',
    'vad_sha256',
    'tts_directory',
    'openrouter_preset',
    'tts_model_file',
    'speaker_id',
  ];

  Future<void> save(BackendSettings settings) async {
    final values = {
      'listen_address': settings.listenAddress,
      'server_hostname': settings.serverHostname,
      'trusted_ca_path': settings.trustedCaPath,
      'port': '${settings.port}',
      'certificate_path': settings.certificatePath,
      'private_key_path': settings.privateKeyPath,
      'pet_device_id': settings.petDeviceId,
      'pet_token': settings.petToken,
      'asr_directory': settings.asrDirectory,
      'vad_model_path': settings.vadModelPath,
      'vad_sha256': settings.vadSha256,
      'tts_directory': settings.ttsDirectory,
      'openrouter_preset': settings.openRouterPreset,
      'tts_model_file': settings.ttsModelFile,
      'speaker_id': '${settings.speakerId}',
    };
    if (values.values.any((value) => value.isEmpty || value.length > 4096)) {
      throw const FormatException('Invalid test configuration.');
    }
    // One protected write prevents a failed save from mixing identities and
    // credentials from two different configurations.
    await secretStore.write(_configKey, jsonEncode(values));
  }

  Future<BackendSettings?> load() async {
    final raw = await secretStore.read(_configKey);
    if (raw == null || raw.length > 65536) return null;
    final Object? decoded;
    try {
      decoded = jsonDecode(raw);
    } on FormatException {
      return null;
    }
    if (decoded is! Map<String, dynamic> ||
        (decoded.length != _keys.length &&
            decoded.length != _keys.length + 2)) {
      return null;
    }
    final values = <String, String>{};
    for (final key in _keys) {
      final value = decoded[key];
      if (value is! String || value.isEmpty || value.length > 4096) return null;
      values[key] = value;
    }
    final port = int.tryParse(values['port']!);
    final speaker = int.tryParse(values['speaker_id']!);
    if (port == null || speaker == null) return null;
    final hostname = decoded['server_hostname'];
    final caPath = decoded['trusted_ca_path'];
    if ((hostname != null &&
            (hostname is! String ||
                hostname.isEmpty ||
                hostname.length > 4096)) ||
        (caPath != null &&
            (caPath is! String || caPath.isEmpty || caPath.length > 4096)) ||
        ((hostname == null) != (caPath == null)) ||
        (decoded.length == _keys.length + 2 && hostname == null)) {
      return null;
    }
    // Legacy test configuration remains readable, but cannot start until a CA
    // has explicitly been selected and the TLS preflight succeeds.
    return BackendSettings(
      listenAddress: values['listen_address']!,
      serverHostname: (hostname as String?) ?? values['listen_address']!,
      trustedCaPath: (caPath as String?) ?? '',
      port: port,
      certificatePath: values['certificate_path']!,
      privateKeyPath: values['private_key_path']!,
      petDeviceId: values['pet_device_id']!,
      petToken: values['pet_token']!,
      asrDirectory: values['asr_directory']!,
      vadModelPath: values['vad_model_path']!,
      vadSha256: values['vad_sha256']!,
      ttsDirectory: values['tts_directory']!,
      openRouterPreset: values['openrouter_preset']!,
      ttsModelFile: values['tts_model_file']!,
      speakerId: speaker,
    );
  }

  Future<void> clear() async {
    await secretStore.delete(_configKey);
  }
}
