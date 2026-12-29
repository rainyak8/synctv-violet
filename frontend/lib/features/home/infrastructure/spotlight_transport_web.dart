import 'dart:js_interop';

import 'package:web/web.dart' as web;

/// A positive same-origin navigation signal lets the feed keep two rows
/// subscribed. Fall back to the smaller limit when timing is unavailable.
bool get multiplexedNavigation {
  try {
    final entries = web.window.performance
        .getEntriesByType('navigation')
        .toDart;
    if (entries.isEmpty) return false;
    final timing = entries.first as web.PerformanceNavigationTiming;
    return timing.nextHopProtocol == 'h2' || timing.nextHopProtocol == 'h3';
  } catch (_) {
    return false;
  }
}
