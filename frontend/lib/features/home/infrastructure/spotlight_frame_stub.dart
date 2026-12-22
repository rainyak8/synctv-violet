import 'dart:ui' as ui;

const bool supportsVideoStill = false;

Stream<ui.Image> extractVideoStill(Uri source, double seconds) =>
    const Stream.empty();
