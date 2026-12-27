import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'main.dart' show background, muted, panel;
import 'pet_hero.dart';
import 'pet_state_view.dart';
import 'phone_backend_panel.dart';
import 'stackchan_discovery.dart';

/// The phone is a stage for Kiwi; the overlay never triggers device actions.
class ImmersiveHome extends StatefulWidget {
  const ImmersiveHome({
    super.key,
    required this.controller,
    required this.openModel,
  });
  final PhoneBackendController controller;
  final VoidCallback openModel;

  @override
  State<ImmersiveHome> createState() => _ImmersiveHomeState();
}

class _ImmersiveHomeState extends State<ImmersiveHome> {
  bool _sending = false;
  String? _feedback;

  Future<void> _express(String name) async {
    if (_sending) return;
    final backend = widget.controller.backend;
    if (backend == null ||
        !backend.petConnected ||
        !backend.supportsExpressions) {
      setState(() => _feedback = 'Expression unavailable.');
      return;
    }
    setState(() {
      _sending = true;
      _feedback = 'Request sent…';
    });
    final result = await backend.requestExpression(name);
    if (!mounted) return;
    setState(() {
      _sending = false;
      _feedback = switch (result) {
        'started' => 'Kiwi accepted the request.',
        'busy' => 'Kiwi is busy. Try again shortly.',
        'unsupported' => 'This expression is not supported.',
        'timeout' => 'No response from Kiwi.',
        'unavailable' => 'Kiwi is not connected.',
        _ => 'Kiwi could not accept the request.',
      };
    });
  }

  Future<void> _sheet(Widget Function(BuildContext) builder) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      barrierColor: Colors.transparent,
      backgroundColor: background,
      shape: const RoundedRectangleBorder(),
      builder: (context) => AnimatedBuilder(
        animation: widget.controller,
        builder: (context, _) => builder(context),
      ),
    );
  }

  void _openMenu() => _sheet(
    (sheetContext) => _SheetFrame(
      title: 'KIWI  //  CONTROL',
      children: [
        _MenuRow(
          number: '01',
          title: 'INTERACT',
          subtitle: 'Expressions',
          onTap: () {
            Navigator.pop(sheetContext);
            _openInteractions();
          },
        ),
        _MenuRow(
          number: '02',
          title: 'PET STATE',
          subtitle: 'Last report & connection',
          onTap: () {
            Navigator.pop(sheetContext);
            _openPetState();
          },
        ),
        _MenuRow(
          number: '03',
          title: 'MODEL',
          subtitle: 'Processing & activity',
          onTap: () {
            Navigator.pop(sheetContext);
            widget.openModel();
          },
        ),
        _MenuRow(
          number: '04',
          title: 'SETTINGS',
          subtitle: 'Phone host & privacy',
          onTap: () {
            Navigator.pop(sheetContext);
            _openSettings();
          },
        ),
      ],
    ),
  );

  void _openInteractions() => _sheet((sheetContext) {
    final b = widget.controller.backend;
    final available =
        b?.petConnected == true && b!.supportsExpressions && !_sending;
    return _SheetFrame(
      title: 'KIWI  //  INTERACT',
      children: [
        const Text(
          'Requests are sent to the physical Kiwi.',
          style: TextStyle(color: muted),
        ),
        const SizedBox(height: 12),
        _MenuRow(
          number: '01',
          title: 'HAPPY FACE',
          subtitle: 'Request an expression',
          onTap: available
              ? () {
                  Navigator.pop(sheetContext);
                  _express('happy');
                }
              : null,
        ),
        _MenuRow(
          number: '02',
          title: 'ALERT FACE',
          subtitle: 'Request an expression',
          onTap: available
              ? () {
                  Navigator.pop(sheetContext);
                  _express('alert');
                }
              : null,
        ),
        if (!available)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 12),
            child: Text(
              'Available when Kiwi is connected and supports expressions.',
              style: TextStyle(color: muted),
            ),
          ),
      ],
    );
  });

  void _openPetState() => _sheet((sheetContext) {
    final c = widget.controller;
    final b = c.backend;
    final starting = c.working || (b?.busy ?? false);
    return _SheetFrame(
      title: 'KIWI  //  PET STATE',
      children: [
        PetStateView(backend: b),
        const SizedBox(height: 12),
        const Text(
          'Pet state is the last reported controller state, not a confirmed physical pose.',
          style: TextStyle(color: muted, fontSize: 12),
        ),
        const SizedBox(height: 10),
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
          trailing: Text(
            b?.petConnected == true ? 'Connected' : 'Not connected',
          ),
        ),
        const Text(
          'Keep this app open while Kiwi uses this phone.',
          style: TextStyle(color: muted),
        ),
        if (c.error != null || b?.error != null)
          Padding(
            padding: const EdgeInsets.only(top: 10),
            child: Text(
              c.error ?? b!.error!,
              style: const TextStyle(color: Colors.orangeAccent),
            ),
          ),
        if (b?.petConnected != true)
          const Padding(
            padding: EdgeInsets.only(top: 12),
            child: Text(
              'Check that Kiwi and this phone are on the same Wi-Fi. For phone host details, open Settings.',
              style: TextStyle(color: muted),
            ),
          ),
        ExpansionTile(
          tilePadding: EdgeInsets.zero,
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
    );
  });

  void _openSettings() => _sheet(
    (context) => _SheetFrame(
      title: 'KIWI  //  SETTINGS',
      children: [
        const Text(
          'PHONE HOST  /  ADVANCED',
          style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 10),
        PhoneBackendPanel(controller: widget.controller),
        const SizedBox(height: 18),
        const Text(
          'PRIVACY  /  DATA',
          style: TextStyle(fontSize: 12, fontWeight: FontWeight.bold),
        ),
        const SizedBox(height: 8),
        const Text(
          'Speech recognition and voice synthesis run on this phone. Recognized transcripts are logged locally; text and context used for model requests are sent to OpenRouter.',
          style: TextStyle(color: muted, height: 1.4),
        ),
      ],
    ),
  );

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: widget.controller,
    builder: (context, _) {
      final c = widget.controller;
      final b = c.backend;
      final connected = b?.petConnected == true;
      final supports = connected && b!.supportsExpressions;
      final starting = c.working || (b?.busy ?? false);
      final status = starting
          ? 'STARTING'
          : connected
          ? 'CONNECTED'
          : b?.running == true
          ? 'WAITING'
          : 'OFFLINE';
      final hint = _feedback != null && connected
          ? _feedback!
          : connected
          ? (supports
                ? 'TAP KIWI TO INTERACT'
                : 'EXPRESSION CONTROL UNAVAILABLE')
          : 'WAITING FOR KIWI';
      return AnnotatedRegion<SystemUiOverlayStyle>(
        value: SystemUiOverlayStyle.dark,
        child: Material(
          color: Colors.white,
          child: SafeArea(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 560),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          const Expanded(
                            child: Text(
                              'KIWI  //  COMPANION',
                              style: TextStyle(
                                color: background,
                                fontSize: 10,
                                fontWeight: FontWeight.w700,
                                letterSpacing: .3,
                              ),
                            ),
                          ),
                          Text(
                            status,
                            style: const TextStyle(
                              color: background,
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 12),
                      const Divider(height: 1, color: background),
                      const SizedBox(height: 14),
                      const Text(
                        'PET  /  01',
                        style: TextStyle(
                          color: Color(0xff8e949e),
                          fontSize: 10,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Expanded(
                        child: Center(
                          child: LayoutBuilder(
                            builder: (context, constraints) {
                              final width = constraints.maxWidth.clamp(
                                0.0,
                                constraints.maxHeight * 4 / 3,
                              );
                              return SizedBox(
                                width: width,
                                child: PetHero(
                                  connected: connected,
                                  onTap: supports && !_sending
                                      ? () => _express('happy')
                                      : null,
                                ),
                              );
                            },
                          ),
                        ),
                      ),
                      Semantics(
                        liveRegion: true,
                        child: Text(
                          hint,
                          style: const TextStyle(
                            color: background,
                            fontSize: 10,
                            fontWeight: FontWeight.w700,
                          ),
                        ),
                      ),
                      const SizedBox(height: 24),
                      const Divider(height: 1, color: background),
                      const SizedBox(height: 15),
                      Row(
                        children: [
                          const Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  'KIWI  /  01',
                                  style: TextStyle(
                                    color: background,
                                    fontSize: 15,
                                    fontWeight: FontWeight.w900,
                                  ),
                                ),
                                SizedBox(height: 4),
                                Text(
                                  'YOUR LITTLE COMPANION',
                                  style: TextStyle(
                                    color: Color(0xff8e949e),
                                    fontSize: 10,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          SizedBox(
                            width: 106,
                            height: 52,
                            child: FilledButton(
                              onPressed: _openMenu,
                              style: FilledButton.styleFrom(
                                backgroundColor: background,
                                foregroundColor: Colors.white,
                                shape: const RoundedRectangleBorder(),
                              ),
                              child: const Text(
                                'MENU',
                                style: TextStyle(
                                  fontSize: 12,
                                  fontWeight: FontWeight.bold,
                                ),
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 18),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}

class _SheetFrame extends StatelessWidget {
  const _SheetFrame({required this.title, required this.children});
  final String title;
  final List<Widget> children;
  @override
  Widget build(BuildContext context) => SafeArea(
    top: false,
    child: ConstrainedBox(
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * .78,
      ),
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(22, 14, 22, 24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    title,
                    style: const TextStyle(
                      color: muted,
                      fontSize: 10,
                      fontWeight: FontWeight.bold,
                      letterSpacing: .5,
                    ),
                  ),
                ),
                TextButton(
                  onPressed: () => Navigator.pop(context),
                  style: TextButton.styleFrom(
                    minimumSize: const Size(48, 48),
                    foregroundColor: Colors.white,
                    shape: const RoundedRectangleBorder(),
                  ),
                  child: const Text(
                    'CLOSE  [ × ]',
                    style: TextStyle(fontSize: 10, fontWeight: FontWeight.bold),
                  ),
                ),
              ],
            ),
            ...children,
          ],
        ),
      ),
    ),
  );
}

class _MenuRow extends StatelessWidget {
  const _MenuRow({
    required this.number,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });
  final String number, title, subtitle;
  final VoidCallback? onTap;
  @override
  Widget build(BuildContext context) => Container(
    decoration: const BoxDecoration(
      border: Border(top: BorderSide(color: panel)),
    ),
    child: ListTile(
      contentPadding: EdgeInsets.zero,
      enabled: onTap != null,
      onTap: onTap,
      leading: Text(
        number,
        style: const TextStyle(
          color: muted,
          fontSize: 10,
          fontWeight: FontWeight.bold,
        ),
      ),
      title: Text(
        title,
        style: const TextStyle(fontSize: 14, fontWeight: FontWeight.bold),
      ),
      subtitle: Text(
        subtitle,
        style: const TextStyle(color: muted, fontSize: 10),
      ),
      trailing: const Text('>', style: TextStyle(fontWeight: FontWeight.bold)),
    ),
  );
}
