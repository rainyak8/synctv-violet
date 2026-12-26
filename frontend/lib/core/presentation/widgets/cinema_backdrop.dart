import 'package:flutter/material.dart';

/// Local decoration for rooms without an authorized image. One shared texture
/// serves all nine scenes. No room information is included in the asset key.
class CinemaBackdrop extends StatelessWidget {
  const CinemaBackdrop({super.key, required this.seed, this.scene});

  final String seed;
  final int? scene;

  static const _count = 9;

  static int _sceneFor(String name) {
    var hash = 5381;
    for (final unit in name.codeUnits) {
      hash = (hash * 33 ^ unit) & 0x7fffffff;
    }
    return hash % _count;
  }

  /// Pick at row construction, independently of scroll and render order.
  /// Keep the preferred scene when possible, skipping recently used ones.
  static List<int> sequence(Iterable<String> seeds) {
    final last = List<int>.filled(_count, -_count);
    final scenes = <int>[];
    for (final seed in seeds) {
      var scene = _sceneFor(seed);
      while (scenes.length - last[scene] <= 5) {
        scene = (scene + 1) % _count;
      }
      last[scene] = scenes.length;
      scenes.add(scene);
    }
    return scenes;
  }

  @override
  Widget build(BuildContext context) {
    final index = (scene ?? _sceneFor(seed)) % _count;
    // The source is a 3x3 contact sheet. Inset each frame by a few pixels
    // to keep neighbouring colours out when downsampling on narrow screens.
    const width = 1672.0;
    const height = 941.0;
    const cellWidth = 548.0;
    const cellHeight = 304.0;
    final x = (index % 3 + .5) * width / 3 - cellWidth / 2;
    final y = (index ~/ 3 + .5) * height / 3 - cellHeight / 2;
    return ColoredBox(
      color: const Color(0xFF19181B),
      child: FittedBox(
        fit: BoxFit.cover,
        clipBehavior: Clip.hardEdge,
        child: SizedBox(
          width: cellWidth,
          height: cellHeight,
          child: Stack(
            clipBehavior: Clip.hardEdge,
            children: [
              Positioned(
                left: -x,
                top: -y,
                width: width,
                height: height,
                child: Image.asset(
                  'assets/artwork/violet-scenes.webp',
                  excludeFromSemantics: true,
                  errorBuilder: (_, _, _) => const SizedBox.shrink(),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
