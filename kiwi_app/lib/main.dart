import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import 'pet_backend/backend_service.dart';
import 'phone_backend_panel.dart';
import 'stackchan_discovery.dart';

const background = Color(0xff16181c);
const panel = Color(0xff2c3038);
const muted = Color(0xffaeb4bf);

void main() => runApp(const KiwiApp());

class KiwiApp extends StatelessWidget {
  const KiwiApp({super.key});

  @override
  Widget build(BuildContext context) => MaterialApp(
    title: 'Kiwi Companion',
    debugShowCheckedModeBanner: false,
    theme: ThemeData(
      brightness: Brightness.dark,
      scaffoldBackgroundColor: background,
      colorScheme: const ColorScheme.dark(
        primary: Colors.white,
        surface: background,
      ),
      useMaterial3: true,
    ),
    home: const CompanionShell(),
  );
}

class CompanionShell extends StatefulWidget {
  const CompanionShell({super.key});

  @override
  State<CompanionShell> createState() => _CompanionShellState();
}

class _CompanionShellState extends State<CompanionShell>
    with WidgetsBindingObserver {
  int page = 0;
  final controller = PhoneBackendController();
  Future<void> _lifecycleWork = Future.value();
  int _lifecycleGeneration = 0;
  bool _foreground = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final state = WidgetsBinding.instance.lifecycleState;
    _foreground =
        state == null ||
        state == AppLifecycleState.resumed ||
        state == AppLifecycleState.inactive;
    if (_foreground) _startOnForeground();
  }

  void _startOnForeground() {
    final generation = ++_lifecycleGeneration;
    _lifecycleWork = _lifecycleWork.then((_) async {
      if (!mounted || !_foreground || generation != _lifecycleGeneration) {
        return;
      }
      await controller.startSaved();
    });
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && !_foreground) {
      _foreground = true;
      _startOnForeground();
    } else if (state == AppLifecycleState.paused ||
        state == AppLifecycleState.detached ||
        state == AppLifecycleState.hidden) {
      if (!_foreground) return;
      _foreground = false;
      _lifecycleGeneration++;
      // Invalidate immediately, then wait for both the old startup and stop
      // before attempting another foreground start.
      final stopping = controller.stop();
      _lifecycleWork = Future.wait([_lifecycleWork, stopping]).then((_) {});
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    body: SafeArea(
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 560),
          child: Column(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  padding: const EdgeInsets.fromLTRB(20, 18, 20, 24),
                  child: AnimatedBuilder(
                    animation: controller,
                    builder: (context, _) => page == 0
                        ? PetHome(
                            backend: controller.backend,
                            stagingSettings: controller.backend?.running == true
                                ? controller.backend!.settings
                                : null,
                          )
                        : ModelScreen(controller: controller),
                  ),
                ),
              ),
              Container(
                decoration: const BoxDecoration(
                  border: Border(top: BorderSide(color: panel)),
                ),
                child: Row(children: [navItem('HOME', 0), navItem('MODEL', 1)]),
              ),
            ],
          ),
        ),
      ),
    ),
  );

  Widget navItem(String label, int index) => Expanded(
    child: Semantics(
      selected: page == index,
      button: true,
      child: TextButton(
        onPressed: () => setState(() => page = index),
        style: TextButton.styleFrom(
          minimumSize: const Size(48, 56),
          foregroundColor: page == index ? Colors.white : muted,
          shape: const RoundedRectangleBorder(),
        ),
        child: Text(
          label,
          style: const TextStyle(
            fontSize: 12,
            fontWeight: FontWeight.w700,
            letterSpacing: 1,
          ),
        ),
      ),
    ),
  );
}

class PetHome extends StatelessWidget {
  const PetHome({super.key, this.backend, this.stagingSettings});
  final PhoneBackendStatus? backend;
  final BackendSettings? stagingSettings;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const SectionHeader(
        eyebrow: 'KIWI  //  COMPANION',
        title: 'YOUR PET',
        trailing: '01  /  HOME',
      ),
      const SizedBox(height: 20),
      LabelRow(
        '01  /  PET PROFILE',
        backend?.petConnected == true
            ? 'CONNECTED'
            : (backend?.running == true ? 'WAITING FOR PET' : 'STATUS UNKNOWN'),
      ),
      const SizedBox(height: 10),
      Container(
        color: Colors.white,
        padding: const EdgeInsets.fromLTRB(16, 16, 16, 18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const LabelRow('KIWI  //  PET 01', '[ 01 ]', dark: true),
            const SizedBox(height: 12),
            Center(
              child: Semantics(
                label: 'Pixel-art portrait of Kiwi',
                image: true,
                child: Image.asset(
                  'assets/kiwi_pixel.png',
                  width: 320,
                  fit: BoxFit.contain,
                  filterQuality: FilterQuality.none,
                ),
              ),
            ),
            const SizedBox(height: 8),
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
            const Text(
              'YOUR LITTLE COMPANION',
              style: TextStyle(
                color: background,
                fontSize: 11,
                fontWeight: FontWeight.w700,
                letterSpacing: .4,
              ),
            ),
          ],
        ),
      ),
      const SizedBox(height: 22),
      const LabelRow('02  /  PET DETAILS', 'CONCEPT PREVIEW'),
      const SizedBox(height: 10),
      Row(
        children: [
          Expanded(
            child: InfoCard(
              title: 'CONNECTION',
              value: backend?.petConnected == true ? 'Connected' : 'Unknown',
              detail: backend?.petConnected == true
                  ? 'PHONE  /  WSS'
                  : 'NOT CONNECTED',
            ),
          ),
          const SizedBox(width: 12),
          const Expanded(
            child: InfoCard(
              title: 'PERSONALITY',
              value: 'Make it yours',
              detail: 'SETTINGS  /  PREVIEW',
            ),
          ),
        ],
      ),
      const SizedBox(height: 14),
      StackChanDiscovery(settings: stagingSettings),
      const SizedBox(height: 14),
      const PreviewButton('PET SETTINGS  /  COMING LATER'),
    ],
  );
}

class ModelScreen extends StatelessWidget {
  const ModelScreen({super.key, required this.controller});
  final PhoneBackendController controller;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      const SectionHeader(
        eyebrow: 'KIWI  //  MODEL INTERFACE',
        title: 'MODEL ACTIVITY',
        trailing: 'PREVIEW',
      ),
      const SizedBox(height: 18),
      Stack(
        children: [
          const AspectRatio(aspectRatio: 1.28, child: MatrixPreview()),
          Positioned.fill(
            child: IgnorePointer(
              child: Padding(
                padding: const EdgeInsets.all(14),
                child: Stack(
                  children: [
                    const Positioned(
                      left: 0,
                      right: 0,
                      top: 0,
                      child: LabelRow(
                        'MATRIX  /  MODEL PRESENCE',
                        '[ PREVIEW ]',
                      ),
                    ),
                    const Positioned(
                      left: 0,
                      right: 0,
                      bottom: 0,
                      child: LabelRow('RADIAL FIELD', 'NO LIVE SIGNAL'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ],
      ),
      const SizedBox(height: 20),
      const LabelRow('01  /  SIGNAL OVERVIEW', 'PREVIEW ONLY'),
      const SizedBox(height: 10),
      const Row(
        children: [
          Expanded(
            child: InfoCard(
              title: 'AUDIO SPECTRUM',
              value: 'Unavailable',
              detail: 'NO LIVE AUDIO',
            ),
          ),
          SizedBox(width: 12),
          Expanded(
            child: InfoCard(
              title: 'MATRIX',
              value: 'Radial field',
              detail: 'VISUAL PREVIEW',
            ),
          ),
        ],
      ),
      const SizedBox(height: 16),
      const Text(
        'The animation is decorative and does not show live model or microphone activity.',
        style: TextStyle(color: muted, fontSize: 13, height: 1.4),
      ),
      const SizedBox(height: 24),
      PhoneBackendPanel(controller: controller),
    ],
  );
}

class SectionHeader extends StatelessWidget {
  const SectionHeader({
    super.key,
    required this.eyebrow,
    required this.title,
    required this.trailing,
  });
  final String eyebrow, title, trailing;
  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        eyebrow,
        style: const TextStyle(
          color: muted,
          fontSize: 11,
          fontWeight: FontWeight.w700,
          letterSpacing: 1,
        ),
      ),
      const SizedBox(height: 10),
      Row(
        crossAxisAlignment: CrossAxisAlignment.end,
        children: [
          Expanded(
            child: Text(
              title,
              style: const TextStyle(
                fontSize: 24,
                height: 1.1,
                fontWeight: FontWeight.w900,
              ),
            ),
          ),
          Text(
            trailing,
            style: const TextStyle(
              color: muted,
              fontSize: 11,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
      const SizedBox(height: 14),
      const Divider(height: 1, color: panel),
    ],
  );
}

class LabelRow extends StatelessWidget {
  const LabelRow(this.left, this.right, {super.key, this.dark = false});
  final String left, right;
  final bool dark;
  @override
  Widget build(BuildContext context) => Row(
    children: [
      Expanded(
        child: Text(
          left,
          style: TextStyle(
            color: dark ? background : muted,
            fontSize: 10,
            fontWeight: FontWeight.w700,
            letterSpacing: .5,
          ),
        ),
      ),
      Text(
        right,
        style: TextStyle(
          color: dark ? background : muted,
          fontSize: 10,
          fontWeight: FontWeight.w600,
        ),
      ),
    ],
  );
}

class InfoCard extends StatelessWidget {
  const InfoCard({
    super.key,
    required this.title,
    required this.value,
    required this.detail,
  });
  final String title, value, detail;
  @override
  Widget build(BuildContext context) => Container(
    constraints: const BoxConstraints(minHeight: 116),
    color: panel,
    padding: const EdgeInsets.all(14),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          style: const TextStyle(
            color: muted,
            fontSize: 10,
            fontWeight: FontWeight.bold,
            letterSpacing: .4,
          ),
        ),
        const SizedBox(height: 12),
        Text(
          value,
          style: const TextStyle(fontSize: 15, fontWeight: FontWeight.w600),
        ),
        const SizedBox(height: 12),
        Text(detail, style: const TextStyle(color: muted, fontSize: 10)),
      ],
    ),
  );
}

class PreviewButton extends StatelessWidget {
  const PreviewButton(this.label, {super.key});
  final String label;
  @override
  Widget build(BuildContext context) => OutlinedButton(
    onPressed: null,
    style: OutlinedButton.styleFrom(
      minimumSize: const Size.fromHeight(50),
      shape: const RoundedRectangleBorder(),
      side: const BorderSide(color: muted),
    ),
    child: Text(
      label,
      style: const TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.bold,
        letterSpacing: .5,
      ),
    ),
  );
}

class MatrixPreview extends StatefulWidget {
  const MatrixPreview({super.key});
  @override
  State<MatrixPreview> createState() => _MatrixPreviewState();
}

class _MatrixPreviewState extends State<MatrixPreview>
    with SingleTickerProviderStateMixin, WidgetsBindingObserver {
  late final Ticker ticker;
  ui.FragmentShader? shader;
  double seconds = 0;
  bool reducedMotion = false;
  bool foreground = true;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    ticker = createTicker(
      (elapsed) => setState(() => seconds = elapsed.inMicroseconds / 1000000),
    );
    loadShader();
  }

  Future<void> loadShader() async {
    try {
      final program = await ui.FragmentProgram.fromAsset(
        'shaders/model_matrix.frag',
      );
      if (!mounted) return;
      setState(() => shader = program.fragmentShader());
      updateTicker();
    } catch (_) {
      // Keep a static, bounded preview if the device cannot load the shader.
    }
  }

  void updateTicker() {
    if (foreground && !reducedMotion && shader != null) {
      if (!ticker.isActive) ticker.start();
    } else if (ticker.isActive) {
      ticker.stop();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    reducedMotion = MediaQuery.disableAnimationsOf(context);
    updateTicker();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    foreground = state == AppLifecycleState.resumed;
    updateTicker();
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    ticker.dispose();
    shader?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
    label: 'Decorative model activity animation. Preview only, no live signal.',
    image: true,
    child: ClipPath(
      clipper: ChamferClipper(),
      child: CustomPaint(
        painter: MatrixPainter(shader, reducedMotion ? 0 : seconds),
        child: const SizedBox.expand(),
      ),
    ),
  );
}

class ChamferClipper extends CustomClipper<Path> {
  @override
  Path getClip(Size size) => Path()
    ..moveTo(12, 0)
    ..lineTo(size.width, 0)
    ..lineTo(size.width, size.height - 12)
    ..lineTo(size.width - 12, size.height)
    ..lineTo(0, size.height)
    ..lineTo(0, 12)
    ..close();
  @override
  bool shouldReclip(ChamferClipper oldClipper) => false;
}

class MatrixPainter extends CustomPainter {
  MatrixPainter(this.shader, this.time);
  final ui.FragmentShader? shader;
  final double time;
  @override
  void paint(Canvas canvas, Size size) {
    if (shader != null) {
      shader!
        ..setFloat(0, size.width)
        ..setFloat(1, size.height)
        ..setFloat(2, time);
      canvas.drawRect(Offset.zero & size, Paint()..shader = shader);
      return;
    }
    canvas.drawRect(Offset.zero & size, Paint()..color = Colors.black);
    final dot = Paint();
    final spacing = math.max(math.min(size.width, size.height) / 35, 5.0);
    for (double y = 0; y < size.height; y += spacing) {
      for (double x = 0; x < size.width; x += spacing) {
        final d =
            (Offset(x, y) - size.center(Offset.zero)).distance /
            math.min(size.width, size.height);
        final opacity = (1 - d * 2).clamp(0.0, 1.0);
        dot.color = Colors.white.withValues(alpha: opacity * .7);
        canvas.drawCircle(Offset(x, y), .5 + opacity, dot);
      }
    }
  }

  @override
  bool shouldRepaint(MatrixPainter oldDelegate) =>
      oldDelegate.shader != shader || oldDelegate.time != time;
}
