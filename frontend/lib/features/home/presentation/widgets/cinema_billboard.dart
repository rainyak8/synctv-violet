import 'package:flutter/material.dart';

/// Align the contents of a full-width cover with the navigation and rails.
double cinemaInset(double width) => ((width - 1480) / 2).clamp(
  (width * 0.04).clamp(16.0, 64.0),
  double.infinity,
);

/// A decorative local still. Unlike a room preview it has no media attribution
/// and can be drawn before sign-in, or while a room cover is loading.
class CinemaStill extends StatelessWidget {
  const CinemaStill({super.key});

  // If an offline client misses the asset, retain a readable dark stage.
  static void _onError(Object _, StackTrace? _) {}

  @override
  Widget build(BuildContext context) => const DecoratedBox(
    decoration: BoxDecoration(
      color: Color(0xff111111),
      image: DecorationImage(
        image: AssetImage('assets/artwork/violet-hero.jpg'),
        fit: BoxFit.cover,
        // Keep the subject in frame when cropping to portrait.
        alignment: Alignment(0.44, -0.12),
        onError: _onError,
      ),
    ),
  );
}

/// Room actions stay in the normal layout so a narrow screen or larger text
/// can grow the cover without clipping the title, actions or focus targets.
class CinemaBillboard extends StatelessWidget {
  const CinemaBillboard({
    super.key,
    required this.backdrop,
    required this.child,
  });

  final Widget backdrop;
  final Widget child;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final width = constraints.maxWidth;
      final inset = cinemaInset(width);
      final height = constraints.minHeight;
      final wide = width >= 800;
      final theme = Theme.of(context);
      final edge = theme.brightness == Brightness.dark
          ? theme.scaffoldBackgroundColor
          : const Color(0xff0a0a0a);
      return Stack(
        fit: StackFit.passthrough,
        children: [
          Positioned.fill(child: backdrop),
          if (wide)
            const Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: [
                      Color(0xe6000000),
                      Color(0xc2000000),
                      Color(0x00000000),
                    ],
                    stops: [0, 0.35, 0.75],
                  ),
                ),
              ),
            ),
          Positioned.fill(
            child: DecoratedBox(
              decoration: BoxDecoration(
                gradient: LinearGradient(
                  begin: Alignment.topCenter,
                  end: Alignment.bottomCenter,
                  colors: [
                    const Color(0x00000000),
                    wide ? const Color(0x62000000) : const Color(0xbc000000),
                    edge,
                  ],
                  stops: wide ? const [0.42, 0.78, 1] : const [0.13, 0.53, 1],
                ),
              ),
            ),
          ),
          Align(
            alignment: Alignment.bottomLeft,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                inset,
                wide ? 60 : height * 0.34,
                inset,
                wide ? (height * 0.14).clamp(40, 94) : 32,
              ),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: wide ? (width * 0.53).clamp(360.0, 750.0) : width,
                ),
                child: child,
              ),
            ),
          ),
        ],
      );
    },
  );
}
