import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Phone-only connection artwork. It never sends device messages itself.
class PetHero extends StatefulWidget {
  const PetHero({super.key, required this.connected, required this.onTap});
  final bool connected;
  final VoidCallback? onTap;

  @override
  State<PetHero> createState() => _PetHeroState();
}

class _PetHeroState extends State<PetHero> with SingleTickerProviderStateMixin {
  late final AnimationController entrance = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1050),
    value: 1,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context) && entrance.isAnimating) {
      entrance.value = 1;
    }
  }

  @override
  void didUpdateWidget(covariant PetHero oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.connected && widget.connected) {
      if (MediaQuery.disableAnimationsOf(context)) {
        entrance.value = 1;
      } else {
        entrance.forward(from: 0);
      }
    } else if (oldWidget.connected && !widget.connected) {
      entrance.stop();
      entrance.value = 1;
    }
  }

  @override
  void dispose() {
    entrance.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
    label: widget.connected
        ? (widget.onTap == null
              ? 'Kiwi, connected. Expression control unavailable.'
              : 'Kiwi, connected. Tap to request a happy expression.')
        : 'Kiwi is not connected.',
    button: widget.connected && widget.onTap != null,
    onTap: widget.connected ? widget.onTap : null,
    child: ExcludeSemantics(
      child: InkWell(
        onTap: widget.connected ? widget.onTap : null,
        child: AspectRatio(
          aspectRatio: 4 / 3,
          child: ClipRect(
            child: AnimatedBuilder(
              animation: entrance,
              builder: (context, _) {
                final t = widget.connected ? entrance.value : 0.0;
                final jumping = widget.connected && t < 1;
                final faceX = jumping
                    ? -1.1 *
                          (1 -
                              Curves.easeOutCubic.transform(
                                (t / .55).clamp(0, 1),
                              ))
                    : 0.0;
                final faceY = jumping
                    ? -0.14 * math.sin(math.pi * (t / .7).clamp(0, 1))
                    : 0.0;
                final throwT = ((t - .38) / .62).clamp(0.0, 1.0);
                return LayoutBuilder(
                  builder: (context, size) => Stack(
                    alignment: Alignment.center,
                    children: [
                      if (widget.connected)
                        Transform.translate(
                          offset: Offset(
                            faceX * size.maxWidth,
                            faceY * size.maxHeight,
                          ),
                          child: Image.asset(
                            'assets/kiwi_face_transparent.png',
                            key: const ValueKey('kiwi-hero-face'),
                            width: size.maxWidth,
                            fit: BoxFit.contain,
                            filterQuality: FilterQuality.none,
                          ),
                        ),
                      if (jumping && t >= .32 && t < .70)
                        Positioned(
                          left: size.maxWidth * .62,
                          top: size.maxHeight * .50,
                          child: SizedBox(
                            width: size.maxWidth * .18,
                            height: size.maxHeight * .13,
                            child: const CustomPaint(painter: _PawPainter()),
                          ),
                        ),
                      if (!widget.connected || t < 1)
                        Transform.translate(
                          offset: Offset(
                            throwT * size.maxWidth * 1.15,
                            -math.sin(math.pi * throwT) * size.maxHeight * .30,
                          ),
                          child: Transform.rotate(
                            angle: throwT * 1.2,
                            child: SizedBox(
                              width: size.maxWidth * .62,
                              height: size.maxHeight * .82,
                              child: const CustomPaint(
                                key: ValueKey('kiwi-hero-404-sign'),
                                painter: _SignPainter(),
                              ),
                            ),
                          ),
                        ),
                    ],
                  ),
                );
              },
            ),
          ),
        ),
      ),
    ),
  );
}

/// A brief pixel paw accent makes the throw readable without changing the face.
class _PawPainter extends CustomPainter {
  const _PawPainter();
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = const Color(0xff16181c)
      ..isAntiAlias = false;
    final u = math.min(size.width / 9, size.height / 6);
    canvas.drawRect(Rect.fromLTWH(0, 2 * u, 7 * u, 3 * u), paint);
    canvas.drawRect(Rect.fromLTWH(5 * u, u, 3 * u, 4 * u), paint);
    canvas.drawRect(Rect.fromLTWH(7 * u, 0, u, 2 * u), paint);
    canvas.drawRect(Rect.fromLTWH(8 * u, u, u, 2 * u), paint);
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}

/// Integer-grid pixel artwork with rough board edges and block lettering.
class _SignPainter extends CustomPainter {
  const _SignPainter();
  @override
  void paint(Canvas canvas, Size size) {
    final scale = math.min(size.width / 38, size.height / 38);
    canvas.save();
    canvas.translate(
      (size.width - 38 * scale) / 2,
      (size.height - 38 * scale) / 2,
    );
    canvas.scale(scale);
    final black = Paint()
      ..color = const Color(0xff16181c)
      ..isAntiAlias = false;
    final wood = Paint()
      ..color = const Color(0xff8e949e)
      ..isAntiAlias = false;
    final light = Paint()
      ..color = Colors.white
      ..isAntiAlias = false;
    void box(double x, double y, double w, double h, Paint p) =>
        canvas.drawRect(Rect.fromLTWH(x, y, w, h), p);
    box(17, 19, 4, 17, black);
    box(18, 20, 2, 15, wood);
    box(2, 8, 34, 14, black);
    box(1, 10, 36, 10, black);
    box(3, 9, 32, 12, wood);
    box(3, 10, 1, 2, black);
    box(34, 18, 1, 2, black);
    box(5, 10, 4, 1, black);
    box(27, 19, 5, 1, black);
    box(5, 15, 2, .5, black);
    box(29, 15, 3, .5, black);
    box(4, 18, 3, 1, light);
    box(30, 10, 3, 1, light);
    const digits = [
      ['1001', '1001', '1111', '0001', '0001'],
      ['1111', '1001', '1001', '1001', '1111'],
      ['1001', '1001', '1111', '0001', '0001'],
    ];
    for (var d = 0; d < digits.length; d++) {
      for (var y = 0; y < 5; y++) {
        for (var x = 0; x < 4; x++) {
          if (digits[d][y][x] == '1') {
            box(7 + d * 9 + x * 1.5, 11 + y * 1.5, 1.5, 1.5, black);
          }
        }
      }
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
