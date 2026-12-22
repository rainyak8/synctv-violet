import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Decorative scenery for rooms without artwork. No network or image cache.
class CinemaBackdrop extends StatelessWidget {
  const CinemaBackdrop({super.key, required this.seed});

  final String seed;

  @override
  Widget build(BuildContext context) {
    final key = seed.runes.fold<int>(0, (hash, c) => (31 * hash + c) & 0xffff);
    return RepaintBoundary(child: CustomPaint(painter: _HorizonPainter(key)));
  }
}

class _HorizonPainter extends CustomPainter {
  const _HorizonPainter(this.seed);

  final int seed;

  // Sky, distant land, last light. Each palette darkens towards the edges.
  static const _palettes = [
    (Color(0xFF14122F), Color(0xFF7967AA), Color(0xFFFFC1A8)),
    (Color(0xFF10182C), Color(0xFF457187), Color(0xFFA5E3D7)),
    (Color(0xFF24132C), Color(0xFFA25F73), Color(0xFFFFCF88)),
    (Color(0xFF111933), Color(0xFF586CAB), Color(0xFFEEBBD7)),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final (night, dusk, light) = _palettes[seed % _palettes.length];
    final random = math.Random(seed);
    final w = size.width;
    final h = size.height;
    final bounds = Offset.zero & size;
    final horizon = h * 0.68;
    final skyline = seed.isOdd;
    final wide = w > h * 1.6;
    final sun = Offset(
      w *
          (wide
              ? 0.76
              : skyline
              ? 0.33
              : 0.67),
      h *
              (wide
                  ? 0.36
                  : skyline
                  ? 0.17
                  : 0.22) +
          random.nextDouble() * h * 0.06,
    );
    final radius =
        size.shortestSide *
        (skyline ? 0.035 : 0.09 + random.nextDouble() * 0.035);
    final brush = Paint();
    canvas.save();
    canvas.clipRect(bounds);
    canvas.drawRect(
      bounds,
      brush
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [night, dusk, light, dusk, night],
          stops: const [0, 0.40, 0.68, 0.69, 1],
        ).createShader(bounds),
    );
    canvas.drawRect(
      bounds,
      brush
        ..shader = RadialGradient(
          center: Alignment(sun.dx / w * 2 - 1, sun.dy / h * 2 - 1),
          radius: 0.6,
          colors: [
            light,
            light.withValues(alpha: 0.38),
            light.withValues(alpha: 0),
          ],
          stops: const [0, 0.38, 1],
        ).createShader(bounds),
    );
    brush.shader = null;
    for (var i = 0; i < 85; i++) {
      final point = Offset(
        random.nextDouble() * w,
        random.nextDouble() * h * 0.4,
      );
      canvas.drawCircle(
        point,
        random.nextDouble() * 0.9,
        brush..color = Colors.white38,
      );
    }
    canvas.drawCircle(
      sun,
      radius,
      brush
        ..color = Colors.white
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [
            const Color(0xFFFFF7E9),
            Color.lerp(light, Colors.white, 0.4)!,
          ],
        ).createShader(Rect.fromCircle(center: sun, radius: radius)),
    );
    brush.shader = null;

    if (skyline) {
      _drawSkyline(canvas, size, random, night, dusk, light);
    } else {
      // Ridgelines recede into the haze. Keep the valley aligned with the light.
      final steps = (w / 2).round().clamp(100, 680);
      for (var layer = 0; layer < 5; layer++) {
        final ridge = Path()..moveTo(0, horizon);
        final phase = random.nextDouble() * math.pi * 2;
        var noise = 0.0;
        for (var i = 0; i <= steps; i++) {
          final x = w * i / steps;
          final t = (x - sun.dx) / h;
          noise = noise * 0.90 + (random.nextDouble() - 0.5) * 0.009;
          final slope = math.min(1.0, t.abs() * 2);
          final peak =
              math.sin(t * 9 + phase) * 0.047 +
              math.sin(t * 23 - phase) * 0.022 +
              math.sin(t * 64 + phase) * 0.008;
          final y =
              horizon -
              h * (0.145 - layer * 0.044 + slope * 0.22 + peak + noise);
          ridge.lineTo(x, math.min(y, horizon));
        }
        ridge.lineTo(w, horizon);
        ridge.close();
        final shade = Color.lerp(dusk, night, 0.15 + layer * 0.21)!;
        brush.color = shade.withValues(alpha: 0.56 + layer * 0.11);
        canvas.drawPath(ridge, brush);
        canvas.save();
        canvas.translate(0, horizon * 2);
        canvas.scale(1, -1);
        canvas.drawPath(ridge, brush..color = shade.withValues(alpha: 0.38));
        canvas.restore();
      }
    }
    // Short horizontal glints break up the reflected shapes on the water.
    for (var i = 0; i < 95; i++) {
      final depth = random.nextDouble();
      final spread = radius * (0.3 + depth);
      final x = sun.dx + (random.nextDouble() - 0.5) * spread;
      final y = horizon + h * depth * 0.32;
      brush.color = light.withValues(alpha: 0.65 * (1 - depth));
      canvas.drawRect(
        Rect.fromCenter(
          center: Offset(x, y),
          width: random.nextDouble() * spread * 0.9,
          height: math.max(0.7, h * 0.002),
        ),
        brush,
      );
    }
    // Fade reflections into the foreground.
    canvas.drawRect(
      bounds,
      brush
        ..color = Colors.white
        ..shader = const LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [Color(0x00090715), Color(0xDA090715)],
          stops: [0.68, 1],
        ).createShader(bounds),
    );
    canvas.restore();
  }

  void _drawSkyline(
    Canvas canvas,
    Size size,
    math.Random random,
    Color night,
    Color dusk,
    Color light,
  ) {
    final h = size.height;
    final w = size.width;
    final horizon = h * 0.68;
    final brush = Paint();
    for (var layer = 0; layer < 3; layer++) {
      final buildings = Path();
      final windows = Path();
      for (var x = 0.0; x < w;) {
        final width = w * (0.015 + random.nextDouble() * 0.032);
        final height = h * (0.10 + 0.26 * random.nextDouble() + layer * 0.035);
        final top = horizon - height;
        buildings.addRect(Rect.fromLTWH(x, top, width, height));
        if (random.nextBool()) {
          buildings.addRect(
            Rect.fromLTWH(
              x + width * 0.2,
              top - height * 0.1,
              width * 0.6,
              height * 0.1,
            ),
          );
          buildings.addRect(
            Rect.fromLTWH(
              x + width * 0.5,
              top - height * 0.25,
              1,
              height * 0.25,
            ),
          );
        }
        if (layer > 0 && width > 8) {
          for (var floor = 1; floor < 12; floor++) {
            if (random.nextBool()) continue;
            windows.addRect(
              Rect.fromLTWH(
                x + width * 0.18,
                top + height * floor / 12,
                width * (random.nextBool() ? 0.24 : 0.58),
                1.4,
              ),
            );
          }
        }
        x += width * (1 + random.nextDouble() * 0.3);
      }
      brush.color = Color.lerp(dusk, night, 0.45 + layer * 0.27)!;
      canvas.drawPath(buildings, brush);
      canvas.save();
      canvas.translate(0, horizon * 2);
      canvas.scale(1, -1);
      canvas.drawPath(
        buildings,
        brush..color = brush.color.withValues(alpha: 0.55),
      );
      canvas.restore();
      canvas.drawPath(windows, brush..color = light.withValues(alpha: 0.32));
    }
  }

  @override
  bool shouldRepaint(_HorizonPainter oldDelegate) => seed != oldDelegate.seed;
}
