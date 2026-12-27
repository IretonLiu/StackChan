import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show debugPrint;

import 'dart:convert';

import 'lan_discovery.dart';
import 'local_asr.dart';
import 'local_tts.dart';
import 'local_vad.dart';
import 'openrouter.dart';
import 'pet_wss_host.dart';
import 'phone_turn_engine.dart';
import 'native_model_verify.dart';
import 'secret_store.dart';
import 'tls_identity_preflight.dart';
import 'verified_models.dart';
import 'whisper_shadow.dart';

const _usePocketTts = bool.fromEnvironment(
  'KIWI_POCKET_TTS',
  defaultValue: true,
);
const _pocketVoice = String.fromEnvironment(
  'KIWI_POCKET_VOICE',
  defaultValue: 'alba',
);

/// Owns the single Android-hosted Kiwi endpoint and its local models. The UI
/// only observes status; audio, transcripts and prompts stay out of it.
class PhoneBackend implements PhoneBackendStatus {
  PhoneBackend({
    required this.vault,
    required this.settings,
    this.onChanged,
    LanDiscovery? lanDiscovery,
    bool? dynamicDiscovery,
  }) : _lan = lanDiscovery ?? LanDiscovery(),
       _dynamicDiscovery =
           dynamicDiscovery ??
           const bool.fromEnvironment('KIWI_DYNAMIC_DISCOVERY');

  final OpenRouterKeyVault vault;
  final BackendSettings settings;
  final void Function()? onChanged;
  final LanDiscovery _lan;
  final bool _dynamicDiscovery;
  StreamSubscription<LanNetwork?>? _networkSubscription;
  Future<void> _networkWork = Future.value();
  bool _networkScheduled = false, _networkDirty = false;
  SecurityContext? _tlsContext;
  PetIdentity? _identity;
  LanNetwork? _boundNetwork;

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
  bool get busy =>
      _busy ||
      (_dynamicDiscovery && _networkSubscription != null && _host == null);
  bool get hasInFlight => _engine?.hasInFlight ?? false;
  @override
  int? get port => _host?.port;

  bool get supportsExpressions => _host?.supportsExpressions ?? false;

  Future<String> requestExpression(String name) async =>
      await _host?.requestExpression(name) ?? 'unavailable';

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
      if (_dynamicDiscovery &&
          InternetAddress.tryParse(settings.serverHostname) != null) {
        throw const FormatException(
          'Dynamic discovery requires a stable DNS certificate identity, not an IP address.',
        );
      }
      final network = _dynamicDiscovery ? await _lan.wifiNetwork() : null;
      final listenAddress = _dynamicDiscovery
          ? network?.address
          : settings.listenAddress;
      checkCancelled();
      final address = listenAddress == null
          ? null
          : InternetAddress.tryParse(listenAddress);
      if (address == null ||
          (_dynamicDiscovery && !LanDiscovery.isPrivateV4(listenAddress))) {
        throw const FormatException(
          'Connect to a private Wi-Fi network before starting the host.',
        );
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
      final hashesOfFiles = Platform.isAndroid
          ? NativeModelHasher.hashFiles
          : null;
      const whisperPrimary = bool.fromEnvironment('KIWI_WHISPER_PRIMARY');
      var verifyMs = 0;
      if (!whisperPrimary) {
        final asrVerify = Stopwatch()..start();
        await verifyModelFiles(
          settings.asrDirectory,
          zipformerModelHashes,
          hashesOfFiles: hashesOfFiles,
        );
        verifyMs = asrVerify.elapsedMilliseconds;
      }
      // Supervised override does not alter saved settings; omitting the define
      // explicitly restores the previously configured model.
      final ttsModelFile = const bool.fromEnvironment('KIWI_TTS_FP16_WEIGHTS')
          ? 'model.fp16.onnx'
          : settings.ttsModelFile;
      final pocketDirectory =
          '${Directory(settings.ttsDirectory).parent.path}/pocket-tts';
      final pocketVerify = Stopwatch()..start();
      if (_usePocketTts) {
        await verifyModelFiles(
          pocketDirectory,
          pocketTtsModelHashes,
          hashesOfFiles: hashesOfFiles,
        );
      } else {
        await verifyModelFiles(
          settings.ttsDirectory,
          kokoroHashesForModel(ttsModelFile),
          hashesOfFiles: hashesOfFiles,
        );
      }
      debugPrint(
        'KIWI_TIMING: model_verify_ms asr=$verifyMs pocket=${pocketVerify.elapsedMilliseconds}',
      );

      checkCancelled();
      final vad = await LocalVad.start(
        modelPath: settings.vadModelPath,
        expectedSha256: settings.vadSha256,
      );
      await vad.close();
      checkCancelled();
      final llm = OpenRouterDecisionClient(preset: settings.openRouterPreset);
      // Fast validated speech model selected by benchmark; operator can
      // override with a compiled model or preset. Actions keep the configured
      // preset for accuracy and security.
      final speechLlm = OpenRouterSpeechClient(
        preset: const String.fromEnvironment(
          'KIWI_SPEECH_MODEL',
          defaultValue: 'mistralai/mistral-small-2603',
        ),
      );
      final asr = LocalAsr(modelDirectory: settings.asrDirectory);
      final whisperDir =
          '${Directory(settings.asrDirectory).parent.path}/whisper-base-en';
      final whisper = whisperPrimary
          ? WhisperShadow(whisperDir, hashesOfFiles: hashesOfFiles)
          : null;
      final tts = LocalTts(
        modelDirectory: settings.ttsDirectory,
        speakerId: settings.speakerId,
        modelFile: ttsModelFile,
        pocketModelDirectory: _usePocketTts ? pocketDirectory : null,
        pocketVoice: _pocketVoice,
        // Pocket model hashes are verified once above before the listener binds;
        // Kokoro retains its worker-load verification.
        verifyModels: !_usePocketTts,
        // Thread count is an opt-in hardware benchmark setting; the
        // conservative default remains two for heat and battery.
        threads: const int.fromEnvironment('KIWI_TTS_THREADS', defaultValue: 2),
        // Pocket uses its clean native voice by default: natural rate/pitch,
        // no robot modulation, and only a mild +3.5 dB gain/limiter. Kokoro
        // keeps its supervised test tuning defines.
        robotStrength: _usePocketTts
            ? const int.fromEnvironment(
                'KIWI_POCKET_TTS_ROBOT_PERCENT',
                defaultValue: 0,
              )
            : const int.fromEnvironment(
                'KIWI_TTS_ROBOT_PERCENT',
                defaultValue: 25,
              ),
        speechGain:
            (_usePocketTts
                ? const int.fromEnvironment(
                    'KIWI_POCKET_TTS_GAIN_PERCENT',
                    defaultValue: 150,
                  )
                : const int.fromEnvironment(
                    'KIWI_TTS_GAIN_PERCENT',
                    defaultValue: 100,
                  )) /
            100.0,
        softLimit: _usePocketTts
            ? const bool.fromEnvironment(
                'KIWI_POCKET_TTS_SOFT_LIMIT',
                defaultValue: true,
              )
            : const bool.fromEnvironment(
                'KIWI_TTS_SOFT_LIMIT',
                defaultValue: false,
              ),
        speed:
            const int.fromEnvironment(
              'KIWI_TTS_SPEED_PERCENT',
              defaultValue: 100,
            ) /
            100.0,
        pitchSemitones:
            const int.fromEnvironment('KIWI_TTS_PITCH_CENTS', defaultValue: 0) /
            100.0,
      );
      engine = PhoneTurnEngine(
        openVad: () => LocalVad.start(
          modelPath: settings.vadModelPath,
          expectedSha256: settings.vadSha256,
        ),
        asr: asr,
        tts: tts,
        llm: llm,
        speechLlm: speechLlm,
        readApiKey: vault.read,
        // Enable negotiated streaming by default; the build define is an
        // explicit rollback switch, not an opt-in requirement.
        streamingEnabled: const bool.fromEnvironment(
          'KIWI_SPEECH_STREAM',
          defaultValue: true,
        ),
        // Comparison and primary modes are opt-in developer builds. The
        // primary mode never silently falls back to another recognizer.
        whisperShadow:
            !whisperPrimary &&
                const bool.fromEnvironment('KIWI_WHISPER_COMPARE')
            ? WhisperShadow(whisperDir, hashesOfFiles: hashesOfFiles)
            : null,
        whisperPrimary: whisper,
      );
      _engine = engine;
      // Pay model-load cost during foreground startup, not the first reply.
      // No audio is captured, generated or delivered during preparation.
      await Future.wait([whisper?.prepare() ?? asr.prepare(), tts.prepare()]);
      checkCancelled();
      final tokenDigest = sha256.convert(utf8.encode(settings.petToken)).bytes;
      final identity = PetIdentity(
        deviceId: settings.petDeviceId,
        tokenSha256: tokenDigest,
      );
      host = await PetWssHost.start(
        address: address,
        port: settings.port,
        tls: tls,
        identity: identity,
        engine: engine,
        onActivity: _onHostActivity,
        streamStartupBufferMillis: _usePocketTts
            ? const int.fromEnvironment(
                'KIWI_POCKET_TTS_STARTUP_BUFFER_MS',
                defaultValue: 150,
              )
            : const int.fromEnvironment(
                'KIWI_TTS_STARTUP_BUFFER_MS',
                defaultValue: 400,
              ),
      );
      checkCancelled();
      if (_dynamicDiscovery) {
        await _lan.advertise(network: network!, port: host.port);
        checkCancelled();
        _tlsContext = tls;
        _identity = identity;
        _boundNetwork = network;
      }
    } on Object catch (exception) {
      if (_dynamicDiscovery) {
        try {
          await _lan.withdraw();
        } on Object {
          /* best effort */
        }
      }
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
    if (_dynamicDiscovery) {
      _networkSubscription = _lan.networkChanges.listen(
        (_) => _scheduleNetworkRebind(),
        onError: (Object _) {
          _error = 'Wi-Fi monitoring failed; host stopped.';
          unawaited(stop());
          onChanged?.call();
        },
      );
    }
  }

  void _onHostActivity(String event) {
    if (event == 'idle') {
      _change(petConnected ? 'connected' : 'waiting');
    } else if (event == 'state') {
      onChanged?.call();
    } else {
      _change(event);
    }
  }

  /// Coalesce network events into bounded work. Always withdraw the old route
  /// before advertising a newly bound TLS listener.
  void _scheduleNetworkRebind() {
    _networkDirty = true;
    if (_networkScheduled) return;
    _networkScheduled = true;
    final generation = _generation;
    _networkWork = _networkWork.then((_) async {
      try {
        while (_networkDirty && generation == _generation) {
          _networkDirty = false;
          await _rebindToCurrentNetwork(generation);
        }
      } finally {
        _networkScheduled = false;
      }
    });
  }

  Future<void> _rebindToCurrentNetwork(int generation) async {
    PetWssHost? replacement;
    try {
      if (generation != _generation) return;
      final network = await _lan.wifiNetwork();
      if (generation != _generation || network == _boundNetwork) return;
      await _lan.withdraw();
      final previous = _host;
      _host = null;
      _boundNetwork = null;
      await previous?.close();
      if (generation != _generation) return;
      if (network == null || !LanDiscovery.isPrivateV4(network.address)) {
        _error = 'Private Wi-Fi unavailable; waiting for network.';
        _change('stopped');
        return;
      }
      final context = _tlsContext;
      final identity = _identity;
      final engine = _engine;
      if (context == null || identity == null || engine == null) return;
      replacement = await PetWssHost.start(
        address: InternetAddress(network.address),
        port: settings.port,
        tls: context,
        identity: identity,
        engine: engine,
        onActivity: _onHostActivity,
        streamStartupBufferMillis: _usePocketTts
            ? const int.fromEnvironment(
                'KIWI_POCKET_TTS_STARTUP_BUFFER_MS',
                defaultValue: 150,
              )
            : const int.fromEnvironment(
                'KIWI_TTS_STARTUP_BUFFER_MS',
                defaultValue: 400,
              ),
      );
      if (generation != _generation) {
        await replacement.close();
        return;
      }
      await _lan.advertise(network: network, port: replacement.port);
      if (generation != _generation) {
        await _lan.withdraw();
        await replacement.close();
        return;
      }
      _host = replacement;
      _boundNetwork = network;
      _error = null;
      _change('waiting');
    } on Object {
      try {
        await _lan.withdraw();
      } on Object {
        /* best effort */
      }
      await replacement?.close();
      if (generation == _generation) {
        _error = 'Could not rebind or advertise the phone host; check Wi-Fi and restart.';
        _change('stopped');
      }
    }
  }

  Future<void> stop() async {
    _generation++;
    await _networkSubscription?.cancel();
    _networkSubscription = null;
    if (_busy) return;
    _busy = true;
    onChanged?.call();
    await _networkWork;
    if (_dynamicDiscovery) {
      try {
        await _lan.withdraw();
      } on Object {
        /* best effort */
      }
    }
    await _host?.close();
    _host = null;
    _boundNetwork = null;
    _tlsContext = null;
    _identity = null;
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
