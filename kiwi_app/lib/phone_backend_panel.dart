import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';

import 'pet_backend/backend_service.dart';
import 'pet_backend/debug_test_profile.dart';
import 'pet_backend/secret_store.dart';

/// UI owner for the foreground-only backend. A lifecycle pause invalidates
/// any in-progress startup.
class PhoneBackendController extends ChangeNotifier {
  PhoneBackendController({SecretStore? secretStore})
    : store = secretStore ?? PlatformSecretStore();
  final SecretStore store;
  PhoneBackend? backend;
  BackendSettings? savedSettings;
  bool working = false, _disposed = false;
  int _generation = 0;
  String? error;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  Future<void> load() async {
    final generation = _generation;
    try {
      final settings = await BackendConfigStore(store).load();
      if (!_disposed && generation == _generation) {
        savedSettings = settings;
        _notify();
      }
    } on Object {
      if (!_disposed && generation == _generation) {
        savedSettings = null;
        error = 'Could not read the protected test configuration.';
        _notify();
      }
    }
  }

  /// Never starts from the debug profile alone: automatic startup requires a
  /// configuration that previously passed preflight and was saved securely.
  Future<void> startSaved() async {
    final generation = _generation;
    await load();
    if (_disposed || generation != _generation) return;
    final settings = savedSettings;
    if (settings != null) await start(settings, '');
  }

  Future<void> start(BackendSettings settings, String apiKey) async {
    if (working || (backend?.running ?? false) || (backend?.busy ?? false)) {
      return;
    }
    if (backend?.hasInFlight ?? false) {
      error = 'Previous native work is still active or failed to start. Wait or restart the app.';
      _notify();
      return;
    }
    final generation = ++_generation;
    working = true;
    error = null;
    _notify();
    PhoneBackend? created;
    try {
      final vault = OpenRouterKeyVault(store);
      if (apiKey.isNotEmpty) await vault.save(apiKey);
      await vault.read();
      if (_disposed || generation != _generation) return;
      created = PhoneBackend(
        vault: vault,
        settings: settings,
        onChanged: _notify,
      );
      backend = created;
      await created.start();
      if (_disposed || generation != _generation) {
        await created.stop();
        return;
      }
      if (!created.running) return;
      // A bad certificate, model or listener must not replace the previously
      // saved test identity. Persist only after successful preflight/startup.
      await BackendConfigStore(store).save(settings);
      if (_disposed || generation != _generation) {
        await created.stop();
        return;
      }
      savedSettings = settings;
    } on Object {
      await created?.stop();
      if (!_disposed && generation == _generation) {
        error = 'Could not save configuration or start the backend. Check the fields and secure storage.';
      }
    } finally {
      working = false;
      _notify();
    }
  }

  Future<void> stop() async {
    _generation++;
    await backend?.stop();
    _notify();
  }

  @override
  void dispose() {
    _disposed = true;
    unawaited(stop());
    super.dispose();
  }
}

class PhoneBackendPanel extends StatefulWidget {
  const PhoneBackendPanel({super.key, required this.controller});
  final PhoneBackendController controller;
  @override
  State<PhoneBackendPanel> createState() => _PhoneBackendPanelState();
}

class _PhoneBackendPanelState extends State<PhoneBackendPanel> {
  final form = GlobalKey<FormState>();
  final address = TextEditingController(),
      port = TextEditingController(text: '8443');
  final hostname = TextEditingController(), caPath = TextEditingController();
  final cert = TextEditingController(), keyPath = TextEditingController();
  final device = TextEditingController(), token = TextEditingController();
  final asr = TextEditingController(),
      vad = TextEditingController(),
      vadHash = TextEditingController();
  final tts = TextEditingController(),
      preset = TextEditingController(),
      apiKey = TextEditingController();
  bool populated = false;

  @override
  void dispose() {
    for (final c in [
      address,
      port,
      hostname,
      caPath,
      cert,
      keyPath,
      device,
      token,
      asr,
      vad,
      vadHash,
      tts,
      preset,
      apiKey,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  void _populate(BackendSettings? settings) {
    // Fall back to non-secret placeholders for the manual setup form.
    final source = settings ?? debugTestProfile;
    if (populated) return;
    populated = true;
    address.text = source.listenAddress;
    hostname.text = source.serverHostname;
    caPath.text = source.trustedCaPath;
    port.text = '${source.port}';
    cert.text = source.certificatePath;
    keyPath.text = source.privateKeyPath;
    device.text = source.petDeviceId;
    asr.text = source.asrDirectory;
    vad.text = source.vadModelPath;
    vadHash.text = source.vadSha256;
    tts.text = source.ttsDirectory;
    preset.text = source.openRouterPreset;
    // The saved token and OpenRouter credential are never displayed again.
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: widget.controller,
    builder: (context, _) {
      final controller = widget.controller;
      _populate(controller.savedSettings);
      final backend = controller.backend;
      final running = backend?.running ?? false;
      final working = controller.working || (backend?.busy ?? false);
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const Text(
            'PHONE BACKEND  /  EXPERIMENTAL',
            style: TextStyle(
              fontSize: 11,
              fontWeight: FontWeight.bold,
              letterSpacing: .6,
            ),
          ),
          const SizedBox(height: 8),
          Text(
            !running
                ? 'Stopped'
                : backend!.petConnected
                ? 'Pet connected'
                : 'Waiting for pet',
          ),
          if (const bool.fromEnvironment('KIWI_DYNAMIC_DISCOVERY'))
            const Text(
              'mDNS discovery enabled: the current Wi-Fi address is selected automatically. The separately configured DNS name and CA establish TLS identity.',
            ),
          if (running) ...[
            Text('Activity: ${backend!.activity}'),
            Text(
              backend.stateReceivedAt == null
                  ? 'Device state: not reported'
                  : 'Last device report: ${backend.deviceState}',
            ),
            Text('Test endpoint: ${backend.settings.endpoint}'),
          ],
          const SizedBox(height: 8),
          const Text(
            'Foreground-only experimental test host. Secure enrollment, certificate provisioning and real-device validation are not implemented. Do not cut over Kiwi or enter production credentials.',
            style: TextStyle(fontSize: 12, color: Colors.orangeAccent),
          ),
          if (controller.error != null || backend?.error != null)
            Text(
              controller.error ?? backend!.error!,
              style: const TextStyle(color: Colors.orangeAccent),
            ),
          if (running || working)
            OutlinedButton(
              onPressed: controller.stop,
              child: Text(working ? 'CANCEL STARTUP' : 'STOP BACKEND'),
            ),
          if (kDebugMode && !running && !working)
            ExpansionTile(
              title: const Text('MANUAL TEST CONFIGURATION'),
              children: [
                Form(
                  key: form,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _field(
                        address,
                        const bool.fromEnvironment('KIWI_DYNAMIC_DISCOVERY')
                            ? 'Fixed-IP rollback address (unused by mDNS)'
                            : 'Phone private IPv4 address',
                      ),
                      _field(port, 'Listen port (1–65535)', numeric: true),
                      _field(hostname, 'Expected device endpoint hostname'),
                      _field(caPath, 'Device trust CA certificate file path'),
                      _field(cert, 'TLS certificate chain file path'),
                      _field(keyPath, 'TLS private key file path'),
                      _field(device, 'Test pet device ID'),
                      _field(
                        token,
                        'Test pet token (blank to retain saved)',
                        secret: true,
                        optional: true,
                      ),
                      _field(asr, 'Zipformer model directory'),
                      _field(vad, 'Silero VAD model file path'),
                      _field(
                        vadHash,
                        'Silero VAD SHA-256 (trusted test manifest)',
                      ),
                      _field(tts, 'Kokoro INT8 model directory'),
                      _field(preset, 'Approved OpenRouter @preset/...'),
                      _field(
                        apiKey,
                        'Test OpenRouter key (blank to retain saved)',
                        secret: true,
                        optional: true,
                      ),
                      FilledButton(
                        onPressed: () {
                          if (!(form.currentState?.validate() ?? false)) return;
                          final parsedPort = int.tryParse(port.text);
                          if (parsedPort == null ||
                              parsedPort < 1 ||
                              parsedPort > 65535) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text(
                                  'Enter a port between 1 and 65535.',
                                ),
                              ),
                            );
                            return;
                          }
                          final savedToken = controller.savedSettings?.petToken;
                          final settings = BackendSettings(
                            listenAddress: address.text.trim(),
                            serverHostname: hostname.text.trim(),
                            trustedCaPath: caPath.text.trim(),
                            port: parsedPort,
                            certificatePath: cert.text.trim(),
                            privateKeyPath: keyPath.text.trim(),
                            petDeviceId: device.text.trim(),
                            petToken: token.text.isEmpty
                                ? (savedToken ?? debugTestProfile.petToken)
                                : token.text,
                            asrDirectory: asr.text.trim(),
                            vadModelPath: vad.text.trim(),
                            vadSha256: vadHash.text.trim(),
                            ttsDirectory: tts.text.trim(),
                            openRouterPreset: preset.text.trim(),
                          );
                          final enteredKey = apiKey.text;
                          apiKey.clear();
                          token.clear();
                          unawaited(controller.start(settings, enteredKey));
                        },
                        child: const Text('START TEST BACKEND'),
                      ),
                      const Text(
                        'Paths must be accessible to the app. A local TLS check verifies this hostname and CA; device trust, DNS and secure enrollment still require separate provisioning.',
                        style: TextStyle(fontSize: 12),
                      ),
                    ],
                  ),
                ),
              ],
            ),
        ],
      );
    },
  );

  Widget _field(
    TextEditingController controller,
    String label, {
    bool secret = false,
    bool optional = false,
    bool numeric = false,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: TextFormField(
      controller: controller,
      obscureText: secret,
      enableSuggestions: !secret,
      autocorrect: !secret,
      keyboardType: numeric ? TextInputType.number : TextInputType.text,
      autofillHints: null,
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
      ),
      validator: (value) => !optional && (value == null || value.trim().isEmpty)
          ? 'Required'
          : null,
    ),
  );
}
