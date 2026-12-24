@TestOn('vm')
library;

import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/features/room/domain/playback_mode_config.dart';
import 'package:synctv_app/features/room/domain/playback_sync_executor.dart';
import 'package:synctv_app/features/room/domain/playback_sync_target.dart';

/// Records every command the sync loop issues, in order, and lets a test
/// flip staleness or throw from any step.
class _FakeSyncPlayer implements SyncedPlaybackPlayer {
  _FakeSyncPlayer({
    this.position = Duration.zero,
    this.duration = const Duration(minutes: 10),
    this.isPlaying = false,
    this.playbackSpeed = 1,
  });

  @override
  bool isInitialized = true;
  @override
  bool isPlaying;
  @override
  double playbackSpeed;
  @override
  Duration position;
  @override
  Duration duration;
  Object? seekError;

  final ops = <String>[];
  int staleAfterOps = 1 << 31;
  int _opCount = 0;

  bool get _stale => _opCount >= staleAfterOps;

  void _record(String op) {
    ops.add(op);
    _opCount++;
  }

  Future<void> _step(String op, Future<void> Function() action) async {
    _record(op);
    return action();
  }

  @override
  Future<void> setPlaybackSpeed(double speed) =>
      _step('speed:$speed', () async => playbackSpeed = speed);

  @override
  Future<void> pause() => _step('pause', () async => isPlaying = false);

  @override
  Future<void> seekTo(Duration target) =>
      _step('seek:${target.inMilliseconds}', () async {
        if (seekError != null) throw seekError!;
        position = target;
      });

  @override
  Future<void> play() => _step('play', () async => isPlaying = true);
}

void main() {
  // Anchor "now" so derivedCurrentTime(status) is deterministic: the status
  // below targets exactly 10s at [now].
  final now = DateTime.fromMillisecondsSinceEpoch(60_000);
  DateTime nowFn() => now;

  SyncTvPlaybackStatus status({
    bool isPlaying = true,
    double currentTime = 10,
    double playbackRate = 1,
    bool live = false,
  }) {
    return SyncTvPlaybackStatus(
      isPlaying: isPlaying,
      currentTime: currentTime,
      playbackRate: playbackRate,
      generatedAtMillis: now.millisecondsSinceEpoch,
      entry: live
          ? RoomMediaEntry(
              id: 'live',
              name: 'live',
              url: 'rtmp://x',
              live: true,
            )
          : RoomMediaEntry(id: 'vod', name: 'vod', url: 'https://x/v.mp4'),
    );
  }

  Future<void> run(
    _FakeSyncPlayer player,
    SyncTvPlaybackStatus status, {
    bool forceSeek = false,
    bool deferAutoSeek = false,
    PlaybackModeConfig config = const PlaybackModeConfig(),
    bool Function()? isCurrentSyncOverride,
    List<Object>? syncErrors,
    int mutateCount = 0,
  }) {
    var mutations = 0;
    return runPlaybackSync(
      player: player,
      status: status,
      config: config,
      forceSeek: forceSeek,
      deferAutoSeek: deferAutoSeek,
      isCurrentSync: isCurrentSyncOverride ?? () => !player._stale,
      onPlayerMutated: () => mutations++,
      onSyncError: syncErrors == null ? (error) {} : syncErrors.add,
      now: nowFn,
    ).then((_) {
      if (mutateCount > 0) expect(mutations, mutateCount);
    });
  }

  test(
    'sync corrects rate, pauses, and skips seek inside drift tolerance',
    () async {
      final player = _FakeSyncPlayer(
        isPlaying: true,
        playbackSpeed: 1,
        position: const Duration(milliseconds: 10200),
      );
      // Paused server status at 10s; player sits 0.2s ahead (below the 1.2s
      // auto-seek threshold), so the loop must fix rate and pause but not seek.
      await run(player, status(isPlaying: false, playbackRate: 2));

      expect(player.ops, ['speed:2.0', 'pause']);
    },
  );

  test('sync seeks on large drift before starting playback', () async {
    final player = _FakeSyncPlayer(isPlaying: false, position: Duration.zero);
    await run(player, status(isPlaying: true, currentTime: 10));

    expect(player.ops, ['seek:10000', 'play']);
  });

  test('a fresh player matching the status only refreshes the UI', () async {
    final player = _FakeSyncPlayer(
      isPlaying: true,
      position: const Duration(seconds: 10),
    );
    await run(player, status(isPlaying: true, currentTime: 10), mutateCount: 1);

    expect(player.ops, isEmpty);
  });

  test('past-end status seeks to the end and forces a pause', () async {
    final player = _FakeSyncPlayer(
      isPlaying: true,
      position: const Duration(seconds: 30),
      duration: const Duration(seconds: 60),
    );
    await run(player, status(isPlaying: true, currentTime: 120));

    expect(player.ops, ['pause', 'seek:60000']);
  });

  test('forced seeks respect the tighter manual drift threshold', () async {
    final player = _FakeSyncPlayer(
      isPlaying: true,
      position: const Duration(milliseconds: 10500),
    );
    // 0.5s drift is below auto-seek (1.2s) but above manual (0.2s).
    await run(
      player,
      status(isPlaying: true, currentTime: 10),
      forceSeek: true,
    );

    expect(player.ops, ['seek:10000']);
  });

  test('buffering defers drift seeks but starts playback and resumes sync when ready', () async {
    final player = _FakeSyncPlayer();
    await run(player, status(playbackRate: 1.5), deferAutoSeek: true);
    await run(
      player,
      status(currentTime: 12, playbackRate: 1.5),
      deferAutoSeek: true,
    );
    expect(player.ops, ['speed:1.5', 'play']);
    await run(player, status(currentTime: 14, playbackRate: 1.5));
    expect(player.ops.last, 'seek:14000');
  });

  test(
    'deferring drift correction preserves explicit seeks and pause',
    () async {
      final player = _FakeSyncPlayer(isPlaying: true);
      await run(player, status(), deferAutoSeek: true, forceSeek: true);
      await run(player, status(isPlaying: false), deferAutoSeek: true);
      expect(player.ops, ['seek:10000', 'pause']);
    },
  );

  test('a remote jump interrupts buffering exactly once', () async {
    final player = _FakeSyncPlayer(isPlaying: true);
    final previous = status(currentTime: 20)
        .copyWith(generatedAtMillis: 58000, version: 1);
    final jump = status(currentTime: 180)
        .copyWith(version: 2, clientOperationId: 'host-seek');
    bool jumped(SyncTvPlaybackStatus old, SyncTvPlaybackStatus next) =>
        roomPositionJumped(
          previous: old,
          next: next,
          driftThresholdSeconds:
              PlaybackModeConfig.defaults.manualSeekDriftThresholdSeconds,
        );
    await run(
      player,
      jump,
      deferAutoSeek: true,
      forceSeek: jumped(previous, jump),
    );
    expect(player.ops, ['seek:180000']);
    // While waiting for the network, the old position can still be reported.
    player.position = Duration.zero;
    await run(player, jump, deferAutoSeek: true, forceSeek: jumped(jump, jump));
    expect(player.ops, ['seek:180000']);
    expect(jumped(previous, jump.copyWith(clientOperationId: '')), isTrue);
    expect(jumped(previous, jump.copyWith(version: 1)), isTrue);
    expect(jumped(jump, jump.copyWith(currentTime: 3)), isFalse);
  });

  test(
    'native scrubbing blocks periodic snapshots but not room commands',
    () async {
      final player = _FakeSyncPlayer(position: const Duration(seconds: 140));
      final previous = status().copyWith(version: 5, clientOperationId: 'old');
      var pending = true;
      Future<void> push(SyncTvPlaybackStatus next, {bool explicit = false}) =>
          run(
            player,
            next,
            forceSeek: explicit,
            isCurrentSyncOverride: () => canDriveRoomPlayer(
              nativeInteractionPending: pending,
              explicit: explicit,
              newRoomCommand: roomPlaybackCommandChanged(
                previous: previous,
                next: next,
              ),
            ),
          );
      await push(previous.copyWith(currentTime: 11));
      await push(previous.copyWith(currentTime: 12, playbackRate: 2));
      expect(player.ops, isEmpty);
      await push(previous.copyWith(currentTime: 90, clientOperationId: 'host'));
      expect(player.ops, ['seek:90000', 'play']);
      await push(
        previous.copyWith(version: 6, currentTime: 65, isPlaying: false),
      );
      expect(player.ops.sublist(2), ['pause', 'seek:65000']);
      await push(
        previous.copyWith(currentTime: 65.5, isPlaying: false),
        explicit: true,
      );
      expect(player.ops.last, 'seek:65500');
      pending = false;
      await push(previous);
      expect(player.ops.sublist(5), ['seek:10000', 'play']);
    },
  );

  test('nonzero browser startup avoids re-seeking a loaded fragment', () async {
    final movie = status(currentTime: 302.5);
    final target = resolvePlaybackSyncTarget(
      status: movie,
      duration: const Duration(minutes: 10),
      now: now,
    );
    bool aligned(Duration? position) => openedAtRoomPosition(
      position: position,
      target: target,
      toleranceSeconds:
          PlaybackModeConfig.defaults.autoSeekDriftThresholdSeconds,
    );
    final player = _FakeSyncPlayer(position: const Duration(seconds: 302));
    expect(aligned(player.position), isTrue);
    await run(player, movie, forceSeek: !aligned(player.position));
    expect(player.ops, ['play']);
    expect(aligned(null), isFalse);
    for (final position in [Duration.zero, const Duration(seconds: 300)]) {
      final missed = _FakeSyncPlayer(position: position);
      expect(aligned(position), isFalse);
      await run(missed, movie, forceSeek: !aligned(position));
      expect(missed.ops, ['seek:302500', 'play']);
    }
  });

  test('clock progress and rate changes are not remote seeks', () {
    final previous = status(
      currentTime: 20,
      playbackRate: 1.5,
    ).copyWith(generatedAtMillis: 58000, version: 1);
    for (final position in [23.0, 23.1]) {
      final next = status(
        currentTime: position,
        playbackRate: 2,
      ).copyWith(clientOperationId: 'host-speed', version: 2);
      expect(
        roomPositionJumped(
          previous: previous,
          next: next,
          driftThresholdSeconds: 0.2,
        ),
        isFalse,
      );
    }
  });

  test('a paused room can resume or rewind without replaying a stale jump', () {
    final previous = status(isPlaying: false, currentTime: 120).copyWith(
      generatedAtMillis: 1000,
      version: 3,
      playingMediaId: 'episode-1',
    );
    final resume = status(currentTime: 120).copyWith(
      version: 4,
      playingMediaId: 'episode-1',
      clientOperationId: 'resume',
    );
    bool jumped(SyncTvPlaybackStatus? old, SyncTvPlaybackStatus next) =>
        roomPositionJumped(
          previous: old,
          next: next,
          driftThresholdSeconds: 0.2,
        );
    // No elapsed playback time accrues during the 59 second pause.
    expect(jumped(previous, resume), isFalse);
    final rewind = resume.copyWith(currentTime: 45, clientOperationId: 'seek');
    expect(jumped(previous, rewind), isTrue);
    expect(jumped(null, rewind), isFalse);
    expect(
      jumped(previous, rewind.copyWith(playingMediaId: 'episode-2')),
      isFalse,
    );
    expect(jumped(rewind, rewind), isFalse);
  });

  test('free mode never auto-seeks but honors explicit forced seeks', () async {
    final player = _FakeSyncPlayer(isPlaying: false, position: Duration.zero);
    await run(
      player,
      status(isPlaying: true, currentTime: 10),
      config: const PlaybackModeConfig(freeModeEnabled: true),
    );
    expect(player.ops, ['play'], reason: 'drift correction is suppressed');

    final forced = _FakeSyncPlayer(isPlaying: false, position: Duration.zero);
    await run(
      forced,
      status(isPlaying: true, currentTime: 10),
      forceSeek: true,
      config: const PlaybackModeConfig(freeModeEnabled: true),
    );
    expect(forced.ops, ['seek:10000', 'play']);
  });

  test('live playback syncs play state without position seeking', () async {
    final player = _FakeSyncPlayer(isPlaying: false, position: Duration.zero);
    await run(player, status(isPlaying: true, currentTime: 10, live: true));

    expect(player.ops, ['play']);
  });

  test('unknown duration still seeks to the derived position', () async {
    final player = _FakeSyncPlayer(
      isPlaying: false,
      position: Duration.zero,
      duration: Duration.zero,
    );
    await run(player, status(isPlaying: true, currentTime: 50));

    expect(player.ops, ['seek:50000', 'play']);
  });

  test('a superseded sync stops after the step that made it stale', () async {
    final player = _FakeSyncPlayer(isPlaying: true, playbackSpeed: 1);
    // Staleness flips right after the rate step: rate is applied but the
    // pause decision must never run against the replaced status.
    player.staleAfterOps = 1;
    await run(player, status(isPlaying: false, playbackRate: 2));

    expect(player.ops, ['speed:2.0']);
  });

  test('staleness after seeking skips the playback start', () async {
    final player = _FakeSyncPlayer(isPlaying: false, position: Duration.zero);
    player.staleAfterOps = 1;
    await run(player, status(isPlaying: true, currentTime: 10));

    expect(player.ops, ['seek:10000']);
  });

  test('player errors are reported to the caller and stop the loop', () async {
    final player = _FakeSyncPlayer(isPlaying: false, position: Duration.zero)
      ..seekError = StateError('player exploded');
    final errors = <Object>[];
    await run(
      player,
      status(isPlaying: true, currentTime: 10),
      syncErrors: errors,
    );

    expect(player.ops, ['seek:10000']);
    expect(errors, hasLength(1), reason: 'the seek failure is surfaced once');
  });

  test('an initially stale sync issues no player commands', () async {
    final player = _FakeSyncPlayer(isPlaying: true);
    await run(
      player,
      status(isPlaying: false, playbackRate: 2),
      isCurrentSyncOverride: () => false,
    );

    expect(player.ops, isEmpty);
  });
}
