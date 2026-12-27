class SyncedClock {
  // A midpoint estimate can be wrong by half of the network RTT. Bound
  // that uncertainty to 500 ms even on an asymmetric, congested connection.
  static const _maxRoundTrip = Duration(seconds: 1);
  // Room clocks refresh every 30 seconds. Give a good sample two
  // refreshes to outlive a temporary queue, without extending its age.
  static const _preferRecentFor = Duration(seconds: 75);
  static const _extraDelay = Duration(milliseconds: 80);
  static const _maxAge = Duration(minutes: 2);
  static const _wallTolerance = Duration(milliseconds: 250);
  static final _sampleAge = Stopwatch();
  static int _offsetMicros = 0;
  static int? _roundTripMicros;
  static DateTime? _syncedAt;

  static bool isSampleCurrent({
    required Duration wallAge,
    required Duration elapsed,
  }) =>
      !elapsed.isNegative &&
      elapsed < _maxAge &&
      (wallAge - elapsed).abs() <= _wallTolerance;

  static bool _hasSample(DateTime local) {
    final syncedAt = _syncedAt;
    if (syncedAt == null) return false;
    if (isSampleCurrent(
      wallAge: local.difference(syncedAt),
      elapsed: _sampleAge.elapsed,
    )) {
      return true;
    }
    // A clock adjustment or extended sleep invalidates the old offset.
    reset();
    return false;
  }

  static DateTime now() {
    final local = DateTime.now();
    if (!_hasSample(local) || _offsetMicros == 0) return local;
    return DateTime.fromMicrosecondsSinceEpoch(
      local.microsecondsSinceEpoch + _offsetMicros,
    );
  }

  static int nowMillis() => now().millisecondsSinceEpoch;

  static int localUnixNanos() => DateTime.now().microsecondsSinceEpoch * 1000;

  static bool get isSynced => _hasSample(DateTime.now());

  static DateTime? get syncedAt => isSynced ? _syncedAt : null;

  static Duration? get roundTripTime =>
      isSynced ? Duration(microseconds: _roundTripMicros!) : null;

  static Duration? get estimatedLatency =>
      isSynced ? Duration(microseconds: _roundTripMicros! ~/ 2) : null;

  static void updateFromServerTime({
    required int clientSentAtNanos,
    required int clientReceivedAtNanos,
    required int serverReceivedAtNanos,
    required int serverSentAtNanos,
    Duration? elapsed,
  }) {
    if (clientSentAtNanos <= 0 ||
        clientReceivedAtNanos <= 0 ||
        serverReceivedAtNanos <= 0 ||
        serverSentAtNanos <= 0 ||
        clientReceivedAtNanos < clientSentAtNanos ||
        serverSentAtNanos < serverReceivedAtNanos) {
      return;
    }

    final clientNanos = clientReceivedAtNanos - clientSentAtNanos;
    // A device clock step during the request also corrupts the midpoint.
    if (elapsed != null &&
        !isSampleCurrent(
          wallAge: Duration(microseconds: clientNanos ~/ 1000),
          elapsed: elapsed,
        )) {
      return;
    }
    final roundTripNanos =
        clientNanos - (serverSentAtNanos - serverReceivedAtNanos);
    // Reversed clocks or impossible processing times cannot calibrate playback.
    // Preserve the last valid sample instead of presenting zero latency.
    if (roundTripNanos < 0 ||
        roundTripNanos > _maxRoundTrip.inMicroseconds * 1000) {
      return;
    }

    final offsetNanos =
        (serverReceivedAtNanos -
            clientSentAtNanos +
            serverSentAtNanos -
            clientReceivedAtNanos) ~/
        2;
    // Epoch nanoseconds lose sub-microsecond precision on the Web. Rounding
    // avoids truncating a nearly exact offset below the target clock tick.
    final offsetMicros = (offsetNanos / 1000).round();
    final roundTripMicros = roundTripNanos ~/ 1000;
    // Extra delay in only one direction moves the midpoint by up to
    // half that delay. Keep the recent, tighter estimate while it is
    // still possible under the new sample. Accept a conflicting clock
    // change immediately, even on a slower connection.
    if (_hasSample(DateTime.now()) &&
        _sampleAge.elapsed < _preferRecentFor &&
        roundTripMicros >= _roundTripMicros! + _extraDelay.inMicroseconds &&
        (offsetMicros - _offsetMicros).abs() * 2 <= roundTripMicros) {
      return;
    }
    _offsetMicros = offsetMicros;
    _roundTripMicros = roundTripMicros;
    _syncedAt = DateTime.now();
    _sampleAge
      ..reset()
      ..start();
  }

  static void reset() {
    _offsetMicros = 0;
    _roundTripMicros = null;
    _syncedAt = null;
    _sampleAge
      ..stop()
      ..reset();
  }
}
