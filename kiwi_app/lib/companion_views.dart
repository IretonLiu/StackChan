import 'package:flutter/material.dart';

import 'main.dart'
    show LabelRow, MatrixPreview, SectionHeader, background, muted, panel;
import 'pet_hero.dart';
import 'pet_state_view.dart';
import 'phone_backend_panel.dart';
import 'stackchan_discovery.dart';

class CompanionHome extends StatefulWidget {
  const CompanionHome({
    super.key,
    required this.controller,
    required this.openModel,
  });
  final PhoneBackendController controller;
  final VoidCallback openModel;
  @override
  State<CompanionHome> createState() => _CompanionHomeState();
}

class _CompanionHomeState extends State<CompanionHome> {
  bool sending = false;
  String? feedback;

  Future<void> _express(String name) async {
    if (sending) return;
    final backend = widget.controller.backend;
    if (backend == null ||
        !backend.petConnected ||
        !backend.supportsExpressions) {
      setState(() => feedback = 'Expression unavailable.');
      return;
    }
    setState(() {
      sending = true;
      feedback = 'Request sent…';
    });
    final result = await backend.requestExpression(name);
    if (!mounted) return;
    setState(() {
      sending = false;
      feedback = switch (result) {
        'started' => 'Kiwi accepted the request.',
        'busy' => 'Kiwi is busy. Try again shortly.',
        'unsupported' => 'This expression is not supported.',
        'timeout' => 'No response from Kiwi.',
        'unavailable' => 'Kiwi is not connected.',
        _ => 'Kiwi could not accept the request.',
      };
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = widget.controller;
    final b = c.backend;
    final connected = b?.petConnected == true;
    final supports = connected && b!.supportsExpressions;
    final starting = c.working || (b?.busy ?? false);
    final state = starting
        ? 'STARTING'
        : connected
        ? 'CONNECTED'
        : b?.running == true
        ? 'WAITING FOR KIWI'
        : 'OFFLINE';
    final detail = starting
        ? 'Preparing the phone host.'
        : connected
        ? 'Connected to this phone.'
        : b?.running == true
        ? 'Phone ready; waiting for Kiwi.'
        : 'The phone host is not running.';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader(
          eyebrow: 'KIWI  //  COMPANION',
          title: 'YOUR PET',
          trailing: '01  /  HOME',
        ),
        const SizedBox(height: 20),
        LabelRow('01  /  PET PROFILE', state),
        const SizedBox(height: 10),
        Container(
          color: Colors.white,
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const LabelRow('KIWI  //  PET 01', '[ 01 ]', dark: true),
              PetHero(
                connected: connected,
                onTap: supports && !sending ? () => _express('happy') : null,
              ),
              const Text(
                'KIWI',
                style: TextStyle(
                  color: background,
                  fontWeight: FontWeight.w900,
                  fontSize: 28,
                  height: 1,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                connected
                    ? (supports
                          ? 'TAP KIWI FOR A HAPPY FACE'
                          : 'EXPRESSION CONTROL UNAVAILABLE')
                    : 'WAITING FOR CONNECTION',
                style: const TextStyle(
                  color: background,
                  fontSize: 11,
                  fontWeight: FontWeight.w700,
                  letterSpacing: .4,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Text(
          detail,
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 6),
        const Text(
          'Keep this app open while Kiwi uses this phone.',
          style: TextStyle(color: muted, height: 1.4),
        ),
        if (c.error != null || b?.error != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(
              c.error ?? b!.error!,
              style: const TextStyle(color: Colors.orangeAccent),
            ),
          ),
        const SizedBox(height: 18),
        PetStateView(backend: b),
        const SizedBox(height: 18),
        const LabelRow('03  /  INTERACT', 'PHYSICAL KIWI'),
        const SizedBox(height: 10),
        Row(
          children: [
            Expanded(
              child: OutlinedButton(
                onPressed: supports && !sending
                    ? () => _express('happy')
                    : null,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(0, 52),
                  shape: const RoundedRectangleBorder(),
                ),
                child: const Text('HAPPY FACE'),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: OutlinedButton(
                onPressed: supports && !sending
                    ? () => _express('alert')
                    : null,
                style: OutlinedButton.styleFrom(
                  minimumSize: const Size(0, 52),
                  shape: const RoundedRectangleBorder(),
                ),
                child: const Text('ALERT FACE'),
              ),
            ),
          ],
        ),
        if (!supports)
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: Text(
              'Available when a connected Kiwi supports expressions.',
              style: TextStyle(color: muted, fontSize: 12),
            ),
          ),
        if (feedback != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Semantics(
              liveRegion: true,
              child: Text(feedback!, style: const TextStyle(color: muted)),
            ),
          ),
        const SizedBox(height: 20),
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
          title: const Text(
            'CONNECTION DETAILS',
            style: TextStyle(
              fontWeight: FontWeight.bold,
              fontSize: 12,
              letterSpacing: .5,
            ),
          ),
          children: [
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Phone host'),
              trailing: Text(
                starting
                    ? 'Starting'
                    : b?.running == true
                    ? 'Running'
                    : 'Stopped',
              ),
            ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Kiwi'),
              trailing: Text(connected ? 'Connected' : 'Not connected'),
            ),
            const Padding(
              padding: EdgeInsets.only(bottom: 12),
              child: Text(
                'Pet state is the last reported controller state, not a confirmed physical pose.',
                style: TextStyle(color: muted, fontSize: 12),
              ),
            ),
            if (!connected)
              const Padding(
                padding: EdgeInsets.only(bottom: 12),
                child: Text(
                  'Check that Kiwi and this phone are on the same Wi-Fi. If the problem continues, open Model for phone host details.',
                  style: TextStyle(color: muted),
                ),
              ),
            TextButton(
              onPressed: widget.openModel,
              child: const Text('PHONE HOST DETAILS'),
            ),
            ExpansionTile(
              title: const Text(
                'LEGACY BLUETOOTH TOOLS',
                style: TextStyle(fontSize: 11),
              ),
              children: [
                StackChanDiscovery(
                  settings: b?.running == true ? b!.settings : null,
                ),
              ],
            ),
          ],
        ),
      ],
    );
  }
}

class PracticalModelScreen extends StatelessWidget {
  const PracticalModelScreen({super.key, required this.controller});
  final PhoneBackendController controller;

  @override
  Widget build(BuildContext context) {
    final backend = controller.backend;
    const whisper = bool.fromEnvironment('KIWI_WHISPER_PRIMARY');
    const pocket = bool.fromEnvironment('KIWI_POCKET_TTS', defaultValue: true);
    const model = String.fromEnvironment(
      'KIWI_SPEECH_MODEL',
      defaultValue: 'mistralai/mistral-small-2603',
    );
    final activity = backend?.running != true
        ? 'Phone host stopped'
        : switch (backend!.activity) {
            'listening' => 'Receiving audio from Kiwi',
            'processing' => 'Processing a turn',
            'speaking' => 'Speech handoff in progress',
            'turn_error' => 'The last turn encountered an error',
            _ => backend.petConnected ? 'Kiwi connected' : 'Waiting for Kiwi',
          };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SectionHeader(
          eyebrow: 'KIWI  //  MODEL INTERFACE',
          title: 'MODEL',
          trailing: '02  /  MODEL',
        ),
        const SizedBox(height: 18),
        const AspectRatio(aspectRatio: 2.2, child: MatrixPreview()),
        const SizedBox(height: 10),
        const Text(
          'Decorative matrix · not a live microphone or model signal',
          style: TextStyle(color: muted, fontSize: 12),
        ),
        const SizedBox(height: 20),
        const LabelRow('01  /  CURRENT ACTIVITY', 'PHONE HOST'),
        const SizedBox(height: 10),
        Container(
          color: panel,
          padding: const EdgeInsets.all(16),
          child: Text(
            activity,
            style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
          ),
        ),
        const SizedBox(height: 20),
        const LabelRow('02  /  PROCESSING', 'CONFIGURED'),
        const SizedBox(height: 10),
        _pipeline(
          'SPEECH RECOGNITION',
          whisper ? 'Whisper base.en · INT8' : 'Zipformer',
          'ON THIS PHONE',
        ),
        _pipeline('SPOKEN RESPONSE', model, 'OPENROUTER'),
        _pipeline(
          'ACTION DECISION',
          backend?.settings.openRouterPreset ??
              controller.savedSettings?.openRouterPreset ??
              'Not configured',
          'OPENROUTER  /  SEPARATE CALL',
        ),
        _pipeline('VOICE', pocket ? 'Pocket TTS' : 'Kokoro', 'ON THIS PHONE'),
        const SizedBox(height: 8),
        const Text(
          'Configured models are not health checks. An action preset may select an underlying model not shown here.',
          style: TextStyle(color: muted, fontSize: 12, height: 1.4),
        ),
        const SizedBox(height: 20),
        const LabelRow('03  /  LAST TURN', 'UNAVAILABLE'),
        const SizedBox(height: 8),
        const Text(
          'A verified end-to-end timing view is not available yet.',
          style: TextStyle(color: muted),
        ),
        const SizedBox(height: 18),
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
          title: const Text(
            'PHONE HOST / ADVANCED',
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
          ),
          children: [PhoneBackendPanel(controller: controller)],
        ),
      ],
    );
  }

  Widget _pipeline(String label, String value, String location) => Container(
    width: double.infinity,
    margin: const EdgeInsets.only(bottom: 2),
    color: panel,
    padding: const EdgeInsets.all(14),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          label,
          style: const TextStyle(
            color: muted,
            fontSize: 10,
            fontWeight: FontWeight.bold,
            letterSpacing: .4,
          ),
        ),
        const SizedBox(height: 5),
        Text(
          value,
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 5),
        Text(location, style: const TextStyle(color: muted, fontSize: 10)),
      ],
    ),
  );
}
