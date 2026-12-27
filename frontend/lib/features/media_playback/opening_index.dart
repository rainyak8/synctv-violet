import 'dart:async';

/// Keep the ordinary 20 s deadline unless this controller is still fetching
/// metadata. Native progress events indicate activity, not a byte count.
Future<void> waitForOpeningIndex(
  Future<void> opening,
  int Function() delivered, {
  int Function()? nativeProgress,
}) {
  const interval = Duration(seconds: 8);
  var previousBytes = 0;
  var previousEvents = 0;
  final baseline = Timer(const Duration(seconds: 12), () {
    previousBytes = delivered();
    previousEvents = nativeProgress?.call() ?? 0;
  });

  Future<void> extend(int remaining) {
    final current = delivered();
    final events = nativeProgress?.call() ?? 0;
    // A native player has no validated index length. Require repeated
    // activity, and allow only three extra intervals (44 s total).
    final downloading = remaining >= 3 && events - previousEvents >= 3;
    if (remaining == 0 || (current <= previousBytes && !downloading)) {
      throw TimeoutException('Video initialization timed out');
    }
    previousBytes = current;
    previousEvents = events;
    return opening.timeout(interval, onTimeout: () => extend(remaining - 1));
  }

  // At most five extra intervals (60 s total), even on a trickling source.
  return opening
      .timeout(const Duration(seconds: 20), onTimeout: () => extend(5))
      .whenComplete(baseline.cancel);
}
