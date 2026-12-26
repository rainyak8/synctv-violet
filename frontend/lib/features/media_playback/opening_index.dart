import 'dart:async';

/// Keep the ordinary 20 s deadline unless this controller delivered new
/// MP4 index bytes in the last eight seconds. Never restart initialization.
Future<void> waitForOpeningIndex(
  Future<void> opening,
  int Function() delivered,
) {
  const interval = Duration(seconds: 8);
  var previous = 0;
  final baseline = Timer(const Duration(seconds: 12), () {
    previous = delivered();
  });

  Future<void> extend(int remaining) {
    final current = delivered();
    if (current <= previous || remaining == 0) {
      throw TimeoutException('Video initialization timed out');
    }
    previous = current;
    return opening.timeout(interval, onTimeout: () => extend(remaining - 1));
  }

  // At most five extra intervals (60 s total), even on a trickling source.
  return opening
      .timeout(const Duration(seconds: 20), onTimeout: () => extend(5))
      .whenComplete(baseline.cancel);
}
