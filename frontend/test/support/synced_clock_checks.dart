import 'package:synctv_app/core/time/synced_clock.dart';

const _baseNanos = 1700000000000000000;

final syncedClockChecks = <String, void Function()>{
  for (final previous in [false, true])
    for (final invalid in [
      'client reversed',
      'server reversed',
      'negative RTT',
    ])
      '$invalid / ${previous ? 'preserve sample' : 'stay unsynced'}': () {
        SyncedClock.reset();
        try {
          if (previous) _validSample();
          final syncedAt = SyncedClock.syncedAt;
          final roundTrip = SyncedClock.roundTripTime;
          SyncedClock.updateFromServerTime(
            clientSentAtNanos: _baseNanos,
            clientReceivedAtNanos:
                _baseNanos +
                (invalid == 'client reversed' ? -100000000 : 100000000),
            serverReceivedAtNanos: _baseNanos + 1000000000,
            serverSentAtNanos:
                _baseNanos +
                (invalid == 'server reversed'
                    ? 900000000
                    : invalid == 'negative RTT'
                    ? 1200000000
                    : 1000000000),
          );
          _require(SyncedClock.isSynced == previous, 'sync state changed');
          _require(
            SyncedClock.syncedAt == syncedAt,
            'sample timestamp changed',
          );
          _require(SyncedClock.roundTripTime == roundTrip, 'RTT changed');
          _expectOffset(previous ? 2000000 : 0);
        } finally {
          SyncedClock.reset();
        }
      },
  for (final offset in [-2000000, 0, 2000000])
    'valid offset ${offset ~/ 1000} ms': () {
      SyncedClock.reset();
      try {
        _validSample(offsetMicros: offset);
        _require(SyncedClock.isSynced, 'sample was not accepted');
        _require(
          SyncedClock.roundTripTime == const Duration(milliseconds: 100),
          'wrong RTT',
        );
        _require(
          SyncedClock.estimatedLatency == const Duration(milliseconds: 50),
          'wrong latency',
        );
        _expectOffset(offset);
      } finally {
        SyncedClock.reset();
      }
    },
  'zero network RTT remains valid': () {
    SyncedClock.reset();
    try {
      SyncedClock.updateFromServerTime(
        clientSentAtNanos: _baseNanos,
        clientReceivedAtNanos: _baseNanos + 100000000,
        serverReceivedAtNanos: _baseNanos,
        serverSentAtNanos: _baseNanos + 100000000,
      );
      _require(SyncedClock.isSynced, 'zero RTT rejected');
      _require(SyncedClock.roundTripTime == Duration.zero, 'wrong zero RTT');
      _expectOffset(0);
    } finally {
      SyncedClock.reset();
    }
  },
  for (final previous in [false, true])
    for (final rtt in [1343, 4480])
      'slow ${rtt}ms reply then normal RTT / previous: $previous': () {
        SyncedClock.reset();
        try {
          if (previous) _validSample();
          final syncedAt = SyncedClock.syncedAt;
          _timedSample(rttMs: rtt, offsetMs: 1240);
          _require(SyncedClock.syncedAt == syncedAt, 'slow sample accepted');
          _expectOffset(previous ? 2000000 : 0);
          _timedSample(rttMs: 199, offsetMs: -319);
          _require(SyncedClock.isSynced, 'good sample did not recover');
          _expectOffset(-319000);
          _timedSample(rttMs: 4160, offsetMs: -2314);
          _expectOffset(-319000);
          _timedSample(rttMs: 203, offsetMs: -320);
          _expectOffset(-320000);
        } finally {
          SyncedClock.reset();
        }
      },
  for (final delayed in [-536, -277])
    'asymmetric 436ms refresh at ${delayed}ms preserves recent room clock': () {
      SyncedClock.reset();
      try {
        _timedSample(rttMs: 175, offsetMs: -406);
        final syncedAt = SyncedClock.syncedAt;
        _timedSample(rttMs: 436, offsetMs: delayed);
        _expectOffset(-406000);
        _require(SyncedClock.syncedAt == syncedAt, 'stale timestamp renewed');
        _require(
          (SyncedClock.roundTripTime!.inMicroseconds - 175000).abs() <= 1,
          'RTT does not match the accepted offset',
        );
        _timedSample(rttMs: 180, offsetMs: -402);
        _expectOffset(-402000);
      } finally {
        SyncedClock.reset();
      }
    },
  'a slower sample can establish a different clock or a new session': () {
    SyncedClock.reset();
    try {
      _timedSample(rttMs: 175, offsetMs: -406);
      _timedSample(rttMs: 436, offsetMs: 1200);
      _expectOffset(1200000);
      _timedSample(rttMs: 178, offsetMs: -400);
      _expectOffset(-400000);
      SyncedClock.reset();
      _timedSample(rttMs: 436, offsetMs: -277);
      _expectOffset(-277000);
    } finally {
      SyncedClock.reset();
    }
  },
  'slow server processing is excluded from the network RTT': () {
    SyncedClock.reset();
    try {
      _timedSample(rttMs: 202, offsetMs: -319, processingMs: 1300);
      _expectOffset(-319000);
      _require(
        (SyncedClock.roundTripTime!.inMicroseconds - 202000).abs() <= 1,
        'server time counted as network delay',
      );
    } finally {
      SyncedClock.reset();
    }
  },
  'a device clock step within a request invalidates the estimate': () {
    SyncedClock.reset();
    try {
      for (final elapsedMs in [100, 1100]) {
        _timedSample(rttMs: 600, offsetMs: 1300, elapsedMs: elapsedMs);
        _require(!SyncedClock.isSynced, 'accepted a wall clock jump');
      }
      _timedSample(rttMs: 180, offsetMs: -3600000);
      _expectOffset(-3600000000);
    } finally {
      SyncedClock.reset();
    }
  },
  'retain a recent sample only while wall and monotonic clocks agree': () {
    bool current(int wall, int elapsed) => SyncedClock.isSampleCurrent(
      wallAge: Duration(seconds: wall),
      elapsed: Duration(seconds: elapsed),
    );
    _require(current(60, 60), 'a brief outage lost calibration');
    _require(!current(120, 120), 'offline calibration never expired');
    _require(!current(-60, 30), 'backward clock step ignored');
    _require(!current(3600, 30), 'forward clock step ignored');
  },
};

void _timedSample({
  required int rttMs,
  required int offsetMs,
  int processingMs = 0,
  int? elapsedMs,
}) {
  final received = _baseNanos + rttMs * 500000 + offsetMs * 1000000;
  SyncedClock.updateFromServerTime(
    clientSentAtNanos: _baseNanos,
    clientReceivedAtNanos: _baseNanos + (rttMs + processingMs) * 1000000,
    serverReceivedAtNanos: received,
    serverSentAtNanos: received + processingMs * 1000000,
    elapsed: Duration(milliseconds: elapsedMs ?? rttMs + processingMs),
  );
}

void _validSample({int offsetMicros = 2000000}) {
  SyncedClock.updateFromServerTime(
    clientSentAtNanos: _baseNanos,
    clientReceivedAtNanos: _baseNanos + 110000000,
    serverReceivedAtNanos: _baseNanos + offsetMicros * 1000 + 50000000,
    serverSentAtNanos: _baseNanos + offsetMicros * 1000 + 60000000,
  );
}

void _expectOffset(int offsetMicros) {
  final before = DateTime.now().microsecondsSinceEpoch + offsetMicros;
  final actual = SyncedClock.now().microsecondsSinceEpoch;
  final after = DateTime.now().microsecondsSinceEpoch + offsetMicros;
  _require(actual >= before && actual <= after, 'unexpected clock offset');
}

void _require(bool condition, String message) {
  if (!condition) throw StateError(message);
}
