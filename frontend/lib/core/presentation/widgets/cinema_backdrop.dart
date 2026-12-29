import 'package:flutter/material.dart';

/// Room titles and access messages are rendered by the surrounding card.
/// Until a verified frame is available there is no image to display.
class CinemaBackdrop extends StatelessWidget {
  const CinemaBackdrop({super.key});

  @override
  Widget build(BuildContext context) =>
      const ColoredBox(color: Color(0xff1e1d25));
}
