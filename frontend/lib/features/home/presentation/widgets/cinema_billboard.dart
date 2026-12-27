import 'package:flutter/material.dart';

/// Align the contents of a full-width cover with the navigation and rails.
double cinemaInset(double width) => ((width - 1480) / 2).clamp(
  (width * 0.04).clamp(16.0, 64.0),
  double.infinity,
);

bool isShortCinemaViewport(Size size) =>
    size.width >= 480 && size.width > size.height && size.height < 500;

double cinemaContentWidth(double width, {required bool short}) => short
    ? (width * 0.6).clamp(320.0, 750.0)
    : width >= 800
    ? (width * 0.53).clamp(360.0, 750.0)
    : width;

double shortCinemaTitleSize(Size size) =>
    (size.height * 0.096).clamp(28.0, 42.0);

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
    this.navigationInset = 0,
    this.credit,
  });

  final Widget backdrop;
  final Widget child;
  final String? credit;
  final double navigationInset;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final width = constraints.maxWidth;
      final inset = cinemaInset(width);
      final height = (constraints.minHeight - navigationInset).clamp(
        0.0,
        double.infinity,
      );
      final short = isShortCinemaViewport(MediaQuery.sizeOf(context));
      final safe = short ? MediaQuery.paddingOf(context) : EdgeInsets.zero;
      final wide = width >= 800 || short;
      final tallCopy =
          width < 360 ||
          width >= 600 ||
          MediaQuery.textScalerOf(context).scale(16) > 20;
      final theme = Theme.of(context);
      // Reserve the same line before and after a late image arrives.
      final creditHeight = MediaQuery.textScalerOf(context).scale(12) * 1.1;
      final bottom = short
          ? (height * 0.09).clamp(18.0, 34.0)
          : wide
          ? (height * 0.14).clamp(40.0, 94.0)
          : 32.0;
      final edge = theme.brightness == Brightness.dark
          ? theme.scaffoldBackgroundColor
          : const Color(0xff0a0a0a);
      return Stack(
        fit: StackFit.passthrough,
        children: [
          Positioned.fill(child: backdrop),
          if (navigationInset > 0)
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: navigationInset + 96,
              child: const IgnorePointer(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    gradient: LinearGradient(
                      begin: Alignment.topCenter,
                      end: Alignment.bottomCenter,
                      colors: [
                        Color(0xef070708),
                        Color(0xb8000000),
                        Color(0x00000000),
                      ],
                      stops: [0, 0.5, 1],
                    ),
                  ),
                ),
              ),
            ),
          if (wide)
            Positioned.fill(
              child: DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    colors: const [
                      Color(0xef080809),
                      Color(0xc4070708),
                      Color(0x00000000),
                    ],
                    stops: short
                        ? const [0, 0.62, 0.84]
                        : const [0, 0.54, 0.76],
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
                    wide ? const Color(0x56000000) : const Color(0xb9000000),
                    edge,
                  ],
                  stops: wide
                      ? const [0.46, 0.81, 1]
                      : tallCopy
                      ? const [0.1, 0.35, 1]
                      : const [0.21, 0.48, 1],
                ),
              ),
            ),
          ),
          if (credit case final source?)
            Positioned(
              right: inset.clamp(safe.right, double.infinity),
              left: inset.clamp(safe.left, double.infinity),
              bottom: safe.bottom + ((bottom - creditHeight) / 2).clamp(3, 9),
              child: Text(
                source,
                textAlign: TextAlign.end,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: Colors.white60,
                  fontSize: 12,
                  height: 1.1,
                ),
              ),
            ),
          Align(
            alignment: Alignment.bottomLeft,
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                inset.clamp(safe.left, double.infinity),
                navigationInset +
                    (short
                        ? 16
                        : wide
                        ? 60
                        : height * (width < 360 ? 0.18 : 0.28)),
                inset.clamp(safe.right, double.infinity),
                bottom.clamp(creditHeight + 6, double.infinity) + safe.bottom,
              ),
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: cinemaContentWidth(width, short: short),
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
