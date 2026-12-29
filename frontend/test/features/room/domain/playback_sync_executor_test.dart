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
    Future<Duration?> Function()? readPausedPosition,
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
      readPausedPosition: readPausedPosition,
      isCurrentSync: isCurrentSyncOverride ?? () => !player._stale,
      onPlayerMutated: () => mutations++,
      onSyncError: syncErrors == null ? (error) {} : syncErrors.add,
      now: nowFn,
    ).then((_) {
      if (mutateCount > 0) expect(mutations, mutateCount);
    });
  }

  group('buffered stall recovery', () {
    final recovery = BufferedStallRecovery();
    setUp(recovery.cancel);
    bool sample(int ms, {bool buffering = false, int? position}) =>
        recovery.observe(
          buffering: buffering,
          now: Duration(milliseconds: ms),
          position: Duration(milliseconds: position ?? ms),
          buffered: const [],
        );
    test('short waits and replayed ready events cannot arm recovery', () {
      expect(sample(0), isFalse);
      expect(sample(100, buffering: true), isFalse);
      expect(sample(449), isFalse);
      expect(sample(5000), isFalse);
      expect(recovery.pending, isFalse);
    });
    test('the first wait starts the clock and recovery expires even on repeated updates', () {
      expect(sample(100, buffering: true), isFalse);
      expect(sample(430, buffering: true), isFalse);
      expect(recovery.isRecovering(const Duration(milliseconds: 430)), isFalse);
      expect(sample(450), isFalse);
      expect(sample(599), isFalse);
      expect(sample(600), isTrue);
      expect(sample(2449), isTrue);
      expect(recovery.isRecovering(const Duration(milliseconds: 2449)), isTrue);
      expect(sample(4449), isTrue);
      expect(
        recovery.isRecovering(const Duration(milliseconds: 4450)),
        isFalse,
      );
      expect(sample(4450), isFalse);
      expect(recovery.pending, isFalse);
    });
    test(
      'a short wait and a cancelled recovery cannot delay the next poll',
      () {
        sample(0, buffering: true);
        sample(349);
        expect(
          recovery.isRecovering(const Duration(milliseconds: 400)),
          isFalse,
        );
        sample(500, buffering: true);
        sample(1000);
        expect(
          recovery.isRecovering(const Duration(milliseconds: 1250)),
          isTrue,
        );
        recovery.cancel();
        expect(
          recovery.isRecovering(const Duration(milliseconds: 1250)),
          isFalse,
        );
      },
    );
    test('a new wait or a superseding command drops the old opportunity', () {
      sample(0, buffering: true);
      expect(sample(750), isFalse);
      sample(800, buffering: true);
      expect(sample(825), isFalse);
      sample(900, buffering: true);
      expect(sample(1600), isFalse);
      expect(sample(1750), isTrue);
      recovery.cancel();
      expect(sample(1800), isFalse);
    });
    test('a ready event and frozen clock cannot trigger a seek', () {
      sample(0, buffering: true);
      expect(sample(700), isFalse);
      expect(sample(1800, position: 700), isFalse);
      expect(sample(2050, position: 799), isFalse);
      expect(sample(2300, position: 800), isTrue);
    });
    test('a discontinuous clock cancels recovery', () {
      for (final next in [690, 30000]) {
        sample(0, buffering: true);
        expect(sample(700), isFalse);
        expect(sample(900, position: next), isFalse);
        expect(recovery.pending, isFalse);
      }
    });
    bool catchUp({
      int current = 8700,
      int start = 8000,
      int end = 11500,
      Duration stalledLead = Duration.zero,
      bool atEnd = false,
      double speed = 1.5,
      PlaybackModeConfig config = PlaybackModeConfig.defaults,
    }) => BufferedStallRecovery.canCatchUp(
      position: Duration(milliseconds: current),
      stalledLead: stalledLead,
      target: PlaybackSyncTarget(positionSeconds: 10, isAtEnd: atEnd),
      playbackRate: speed,
      config: config,
      buffered: [(Duration(milliseconds: start), Duration(milliseconds: end))],
    );
    test('ignore the unusable buffer already reported during starvation', () {
      for (final end in [64, 63]) {
        recovery.observe(
          buffering: true,
          now: Duration(milliseconds: 64 - end),
          position: const Duration(seconds: 8),
          buffered: [
            (Duration.zero, Duration(seconds: end)),
            (const Duration(seconds: 70), const Duration(seconds: 90)),
          ],
        );
      }
      sample(2400, position: 8000);
      expect(sample(2600, position: 8300), isTrue);
      final lead = recovery.stalledLead;
      expect(lead, const Duration(seconds: 56));
      expect(catchUp(stalledLead: lead, end: 66063), isFalse);
      expect(catchUp(stalledLead: lead, end: 67499), isFalse);
      expect(catchUp(stalledLead: lead, end: 67500), isTrue);
      sample(2800, buffering: true);
      expect(recovery.stalledLead, Duration.zero);
    });
    test(
      'obey the automatic threshold on both the poll and the browser clock',
      () {
        expect(catchUp(), isTrue);
        expect(catchUp(current: 8801), isFalse);
        expect(catchUp(current: 10500), isFalse);
        expect(catchUp(atEnd: true), isFalse);
        expect(
          catchUp(config: const PlaybackModeConfig(freeModeEnabled: true)),
          isFalse,
        );
        expect(
          catchUp(
            config: const PlaybackModeConfig(
              autoSeekDriftThresholdSeconds: 1.5,
            ),
          ),
          isFalse,
        );
      },
    );
    test('a confirmed buffered stall can leave a subsecond gap', () async {
      const ordinary = PlaybackModeConfig.defaults;
      final recoveryMode = ordinary.forBufferedStall;
      expect(catchUp(current: 9100, config: ordinary), isFalse);
      expect(catchUp(current: 9100, config: recoveryMode), isTrue);
      expect(catchUp(current: 9810, config: recoveryMode), isFalse);
      expect(catchUp(current: 9100, end: 11499, config: recoveryMode), isFalse);
      expect(catchUp(current: 10300, config: recoveryMode), isFalse);

      final player = _FakeSyncPlayer(
        position: const Duration(milliseconds: 9100),
        isPlaying: true,
      );
      await run(player, status());
      expect(player.ops, isEmpty);
      await run(player, status(), config: recoveryMode);
      await run(player, status());
      expect(player.ops, ['seek:10000']);
      expect(ordinary.autoSeekDriftThresholdSeconds, 1.2);
    });
    test('a stall preserves user tolerances and free mode', () {
      for (final config in const [
        PlaybackModeConfig(autoSeekDriftThresholdSeconds: 1.5),
        PlaybackModeConfig(autoSeekDriftThresholdSeconds: 0.1),
        PlaybackModeConfig(manualSeekDriftThresholdSeconds: 1.8),
        PlaybackModeConfig(freeModeEnabled: true),
      ]) {
        expect(config.forBufferedStall, same(config));
      }
      const custom = PlaybackModeConfig(manualSeekDriftThresholdSeconds: 0.6);
      expect(catchUp(current: 9490, config: custom.forBufferedStall), isFalse);
      expect(catchUp(current: 9300, config: custom.forBufferedStall), isTrue);
    });
    test(
      'require one uninterrupted second after the room target at its rate',
      () {
        expect(catchUp(end: 11499), isFalse);
        expect(catchUp(start: 8701), isFalse);
        expect(catchUp(speed: 0), isFalse);
        expect(catchUp(end: 11000, speed: 1), isTrue);
        expect(
          BufferedStallRecovery.canCatchUp(
            position: const Duration(milliseconds: 8700),
            stalledLead: Duration.zero,
            target: const PlaybackSyncTarget(positionSeconds: 10),
            playbackRate: 1,
            config: PlaybackModeConfig.defaults,
            buffered: const [
              (Duration(seconds: 8), Duration(seconds: 9)),
              (Duration(seconds: 9), Duration(seconds: 12)),
            ],
          ),
          isFalse,
        );
      },
    );
  });

  group('playing seek completion', () {
    final before = status(currentTime: 1).copyWith(version: 5);
    final after = status().copyWith(version: 6, clientOperationId: 'seek');
    final span = (const Duration(seconds: 8), const Duration(seconds: 12));
    const config = PlaybackModeConfig();
    const target = PlaybackSyncTarget(positionSeconds: 10);
    const behind = Duration(milliseconds: 9280);
    late BufferedSeekAlignment alignment;
    setUp(() {
      alignment = BufferedSeekAlignment()
        ..observe(previous: before, next: after, config: config);
    });

    bool take({
      int elapsed = 2000,
      double speed = 1,
      List<(Duration, Duration)>? ranges,
    }) => alignment.take(
      sinceSeek: Duration(milliseconds: elapsed),
      target: target,
      position: behind,
      playbackRate: speed,
      buffered: ranges ?? [span],
    );

    test('a local seek can align once after its matching acknowledgement', () {
      final optimistic = after.copyWith(version: 5);
      alignment.awaitSeekConfirmation('seek');
      expect(take(), isFalse);
      alignment.observe(previous: optimistic, next: after, config: config);
      expect(alignment.pending, isTrue);
      expect(alignment.protectAutomatic(const Duration(seconds: 2)), isFalse);
      expect(take(elapsed: 799), isFalse);
      expect(take(ranges: []), isFalse);
      expect(take(), isTrue);
      alignment.observe(previous: after, next: after, config: config);
      expect(take(), isFalse);
    });

    test(
      'a rejected or superseded local seek cannot arm a late correction',
      () {
        final optimistic = after.copyWith(version: 5);
        alignment.awaitSeekConfirmation('seek');
        alignment.rejectSeek('seek');
        alignment.observe(previous: optimistic, next: after, config: config);
        expect(take(), isFalse);
        alignment.awaitSeekConfirmation('seek');
        alignment.observe(
          previous: optimistic,
          next: after.copyWith(isPlaying: false),
          config: config,
        );
        alignment.observe(previous: after, next: after, config: config);
        expect(take(), isFalse);
      },
    );

    test(
      'cold automatic retries are bounded and do not block a buffered finish',
      () {
        alignment.observeAutomaticSeek(
          position: const Duration(seconds: 5),
          target: const Duration(seconds: 8),
          status: after,
          config: config,
        );
        expect(alignment.protectAutomatic(const Duration(seconds: 6)), isTrue);
        expect(take(elapsed: 6000, ranges: []), isFalse);
        expect(alignment.protectAutomatic(const Duration(seconds: 8)), isFalse);
        expect(take(elapsed: 8000), isTrue);
        expect(alignment.protectAutomatic(const Duration(seconds: 2)), isFalse);
        expect(take(elapsed: 9000), isFalse);
      },
    );

    test('a forward seek from a suspended player can finish once', () async {
      const defaults = PlaybackModeConfig.defaults;
      expect(defaults.usesDefaultSync, isTrue);
      for (final mode in [
        defaults.copyWith(freeModeEnabled: true),
        defaults.copyWith(autoSeekDriftThresholdSeconds: 1.3),
        defaults.copyWith(manualSeekDriftThresholdSeconds: .3),
      ]) {
        expect(mode.usesDefaultSync, isFalse);
      }
      final player = _FakeSyncPlayer(
        position: const Duration(seconds: 4),
        isPlaying: false,
      );
      final pausedAt = player.position;
      await run(player, after);
      expect(player.ops, ['seek:10000', 'play']);
      expect(player.position, greaterThan(pausedAt));
      alignment.observeOpening(status: after, config: defaults);
      expect(take(ranges: []), isFalse);
      expect(alignment.protectAutomatic(const Duration(seconds: 2)), isFalse);
      expect(take(), isTrue);
      expect(take(), isFalse);
    });

    test('one buffered finish after joining a moving room', () async {
      alignment.cancel();
      alignment.observeOpening(status: after, config: config);
      expect(take(elapsed: 799), isFalse);
      expect(take(ranges: []), isFalse);
      final player = _FakeSyncPlayer(
        position: const Duration(milliseconds: 9750),
        isPlaying: true,
      );
      await run(player, after, forceSeek: take());
      expect(player.ops, ['seek:10000']);
      alignment.observe(previous: after, next: after, config: config);
      expect(take(), isFalse);
    });

    test('opening paused, live or in free mode cannot arm a correction', () {
      alignment.observeOpening(
        status: status(isPlaying: false),
        config: config,
      );
      expect(take(), isFalse);
      alignment.observeOpening(status: status(live: true), config: config);
      expect(take(), isFalse);
      alignment.observeOpening(
        status: after,
        config: const PlaybackModeConfig(freeModeEnabled: true),
      );
      expect(take(), isFalse);
    });

    test('one correction after a 720 ms stall, none on replay', () async {
      final player = _FakeSyncPlayer(position: behind, isPlaying: true);
      await run(player, after);
      expect(player.ops, isEmpty);
      expect(take(elapsed: 799), isFalse);
      expect(take(ranges: []), isFalse);
      await run(player, after, forceSeek: take());
      expect(player.ops, ['seek:10000']);
      alignment.observe(previous: after, next: after, config: config);
      player.position = behind;
      await run(player, after, forceSeek: take());
      expect(player.ops, ['seek:10000']);
    });

    test('one buffered finish after an automatic stall correction', () async {
      final player = _FakeSyncPlayer(
        position: const Duration(milliseconds: 7496),
        isPlaying: true,
      );
      alignment.cancel();
      final stale = player.position;
      await run(player, after);
      expect(player.ops, ['seek:10000']);
      alignment.observeAutomaticSeek(
        position: stale,
        target: player.position,
        status: after,
        config: config,
      );
      expect(take(elapsed: 650), isFalse);
      expect(take(ranges: []), isFalse);
      final later = after.copyWith(currentTime: 12);
      player.position = const Duration(milliseconds: 11720);
      final finish = alignment.take(
        sinceSeek: const Duration(seconds: 2),
        target: const PlaybackSyncTarget(positionSeconds: 12),
        position: player.position,
        playbackRate: 1,
        buffered: [(span.$1, const Duration(seconds: 13))],
      );
      await run(player, later, forceSeek: finish);
      expect(player.ops, ['seek:10000', 'seek:12000']);
      alignment.observe(previous: after, next: later, config: config);
      expect(take(), isFalse);
    });

    test(
      'a rendition catch-up respects the configured seek tolerance',
      () async {
        const start = Duration(milliseconds: 61565);
        const target = Duration(milliseconds: 71543);
        const position = Duration(milliseconds: 72775);
        final later = after.copyWith(currentTime: 73.543);
        for (final tolerance in [0.2, 0.9]) {
          final mode = config.copyWith(
            manualSeekDriftThresholdSeconds: tolerance,
          );
          alignment.observeAutomaticSeek(
            position: start,
            target: target,
            status: after.copyWith(currentTime: 71.543),
            config: mode,
          );
          bool finish() => alignment.take(
            sinceSeek: const Duration(seconds: 2),
            target: const PlaybackSyncTarget(positionSeconds: 73.543),
            position: position,
            playbackRate: 1,
            buffered: [
              (
                const Duration(milliseconds: 69632),
                const Duration(milliseconds: 77824),
              ),
            ],
          );
          final player = _FakeSyncPlayer(position: position, isPlaying: true);
          await run(player, later, config: mode);
          expect(player.ops, isEmpty);
          await run(player, later, config: mode, forceSeek: finish());
          expect(player.ops, tolerance == 0.2 ? ['seek:73543'] : isEmpty);
          expect(finish(), isFalse);
        }
      },
    );

    test('automatic alignment excludes rewind, pause, live and free mode', () {
      for (final (next, mode, from) in [
        (after, config, 12800),
        (after.copyWith(isPlaying: false), config, 7200),
        (status(live: true), config, 7200),
        (after, const PlaybackModeConfig(freeModeEnabled: true), 7200),
      ]) {
        alignment.observeAutomaticSeek(
          position: Duration(milliseconds: from),
          target: const Duration(seconds: 10),
          status: next,
          config: mode,
        );
        expect(take(), isFalse);
      }
    });

    test('do not cross a hole or shorten the one-second reserve at 1.5x', () {
      expect(
        take(
          ranges: [
            (span.$1, const Duration(milliseconds: 9400)),
            (const Duration(milliseconds: 9800), span.$2),
          ],
        ),
        isFalse,
      );
      expect(
        take(
          speed: 1.5,
          ranges: [(span.$1, const Duration(milliseconds: 11499))],
        ),
        isFalse,
      );
      expect(take(speed: 1.5), isTrue);
      expect(take(speed: 1.5), isFalse);
    });

    test('leave a nearly aligned player alone', () async {
      final player = _FakeSyncPlayer(
        position: const Duration(milliseconds: 9880),
        isPlaying: true,
      );
      await run(player, after, forceSeek: take());
      expect(player.ops, isEmpty);
      expect(take(), isFalse);
    });

    test('pause, changed source, new speed and free mode supersede a seek', () {
      for (final next in [
        after.copyWith(isPlaying: false),
        status(live: true),
        after.copyWith(version: 7, playbackRate: 1.5),
      ]) {
        alignment.observe(previous: before, next: after, config: config);
        alignment.observe(previous: after, next: next, config: config);
        expect(take(), isFalse);
      }
      alignment.observe(
        previous: before,
        next: after,
        config: const PlaybackModeConfig(freeModeEnabled: true),
      );
      expect(take(), isFalse);
    });

    test('expiry and cancellation prevent stale catch-up', () {
      expect(take(elapsed: 12000), isFalse);
      expect(take(), isFalse);
      alignment.observe(previous: before, next: after, config: config);
      alignment.cancel();
      expect(take(), isFalse);
    });
  });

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

  test('repeated past-end pushes settle once and replay still seeks', () async {
    final player = _FakeSyncPlayer(
      isPlaying: true,
      duration: const Duration(microseconds: 360928125),
    );
    for (var i = 0; i < 5; i++) {
      await run(player, status(currentTime: 400));
    }
    expect(player.ops, ['pause', 'seek:360928']);
    expect(player.position, player.duration);
    await run(player, status(currentTime: 0));
    expect(player.ops.sublist(2), ['seek:0', 'play']);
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

  test('cold retries wait for continuous buffer at the requested rate', () {
    const before = Duration(seconds: 9);
    const gap = Duration(milliseconds: 10800);
    const end = Duration(milliseconds: 11500);
    const full = [(before, end)];
    bool defer({
      int? elapsed = 1000,
      bool buffering = false,
      double rate = 1.5,
      List<(Duration, Duration)> ranges = full,
    }) => shouldDeferPlaybackDrift(
      isBuffering: buffering,
      sinceSeek: elapsed == null ? null : Duration(milliseconds: elapsed),
      targetSeconds: 10,
      playbackRate: rate,
      buffered: ranges,
    );

    expect(defer(elapsed: 100), isTrue);
    expect(defer(), isFalse);
    expect(defer(rate: 2), isTrue);
    expect(defer(buffering: true), isTrue);
    expect(
      defer(ranges: [(before, gap), (end, const Duration(seconds: 20))]),
      isTrue,
    );
    expect(defer(elapsed: 2500, ranges: []), isTrue);
    expect(defer(elapsed: 2600, ranges: []), isFalse);
    // New controller or first snapshot on a reconnected room.
    expect(defer(elapsed: null, ranges: []), isFalse);
  });

  test(
    'slow playback bounds corrections and accepts a new distant seek',
    () async {
      final player = _FakeSyncPlayer(isPlaying: true);
      int? lastSeek;
      var command = status().copyWith(version: 1);
      Future<void> push(int second, SyncTvPlaybackStatus next) async {
        final deferred = shouldDeferPlaybackDrift(
          isBuffering: false,
          sinceSeek: lastSeek == null
              ? null
              : Duration(seconds: second - lastSeek!),
          targetSeconds: next.currentTime,
          playbackRate: next.playbackRate,
          buffered: const [(Duration.zero, Duration(seconds: 2))],
        );
        final force = shouldFollowRoomSeek(
          previous: command,
          next: next,
          config: PlaybackModeConfig.defaults,
          deferDriftSeek: deferred,
          nativeInteractionPending: false,
        );
        command = next;
        final count = player.ops.length;
        await run(player, next, forceSeek: force, deferAutoSeek: deferred);
        if (player.ops.skip(count).any((op) => op.startsWith('seek:'))) {
          lastSeek = second;
        }
      }

      for (var i = 0; i <= 4; i++) {
        await push(i, command.copyWith(currentTime: 10.0 + 2 * i));
      }
      expect(player.ops, ['seek:10000', 'seek:16000']);
      await push(
        5,
        command.copyWith(
          currentTime: 178,
          version: 2,
          clientOperationId: 'jump',
        ),
      );
      await push(6, command);
      expect(player.ops, ['seek:10000', 'seek:16000', 'seek:178000']);
      await push(7, command.copyWith(isPlaying: false, playbackRate: 1.5));
      expect(player.ops.sublist(3), ['speed:1.5', 'pause']);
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

  test(
    'an outage holds stale timer corrections until a fresh room clock',
    () async {
      final player = _FakeSyncPlayer(
        isPlaying: true,
        position: const Duration(milliseconds: 81500),
      );
      bool canDrive({required bool waiting, bool explicit = false}) =>
          canDriveRoomPlayer(
            nativeInteractionPending: false,
            explicit: explicit,
            newRoomCommand: false,
            awaitingRoomClock: waiting,
          );
      expect(canDrive(waiting: true, explicit: true), isTrue);
      final stale = status(currentTime: 90, playbackRate: 2);
      await run(
        player,
        stale,
        isCurrentSyncOverride: () => canDrive(waiting: true),
      );
      expect(player.ops, isEmpty);

      final paused = status(
        isPlaying: false,
        currentTime: 81.05,
        playbackRate: 1.5,
      );
      bool follow({
        bool recovered = true,
        bool free = false,
        bool gesture = false,
      }) => shouldFollowRoomSeek(
        previous: stale,
        next: paused,
        config: PlaybackModeConfig(freeModeEnabled: free),
        deferDriftSeek: false,
        nativeInteractionPending: gesture,
        recoveredRoomClock: recovered,
      );
      expect(follow(free: true), isFalse);
      expect(follow(gesture: true), isFalse);
      expect(follow(recovered: false), isFalse);
      await run(
        player,
        paused,
        forceSeek: follow(),
        isCurrentSyncOverride: () => canDrive(waiting: false),
      );
      await run(player, paused);
      expect(player.ops, ['speed:1.5', 'pause', 'seek:81050']);
      await run(player, paused.copyWith(isPlaying: true));
      expect(player.ops.last, 'play');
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

  group('remote pause on a continuous buffer', () {
    final playing = status(
      currentTime: 1442.338,
      playbackRate: 1.5,
    ).copyWith(generatedAtMillis: 16784, version: 210);
    final pause = playing.copyWith(
      isPlaying: false,
      currentTime: 1489.358,
      generatedAtMillis: 48135,
      version: 211,
    );
    const start = Duration(seconds: 1420);
    const end = Duration(seconds: 1493);
    const ranges = [(start, end)];
    const lagging = Duration(milliseconds: 1488683);

    bool follow({
      SyncTvPlaybackStatus? previous,
      SyncTvPlaybackStatus? next,
      Duration? position = lagging,
      List<(Duration, Duration)> buffered = ranges,
      bool free = false,
      bool gesture = false,
    }) => shouldFollowRoomSeek(
      previous: previous ?? playing,
      next: next ?? pause,
      config: PlaybackModeConfig(freeModeEnabled: free),
      deferDriftSeek: false,
      nativeInteractionPending: gesture,
      playingPosition: position,
      buffered: buffered,
    );

    test('one correction after a rate change, none on replay', () async {
      for (final position in [const Duration(milliseconds: 1489175), lagging]) {
        final player = _FakeSyncPlayer(
          duration: const Duration(hours: 1),
          position: position,
          playbackSpeed: 1.5,
          isPlaying: true,
        );
        await run(player, pause, forceSeek: follow(position: position));
        await run(player, pause, forceSeek: follow(previous: pause));
        expect(player.ops, ['pause', if (position == lagging) 'seek:1489358']);
      }
    });

    test('no added seeks across gaps, cold media or native gestures', () {
      const gap = Duration(seconds: 1489);
      expect(follow(buffered: []), isFalse);
      expect(follow(buffered: [(start, gap), (gap, end)]), isFalse);
      expect(
        follow(buffered: [(start, const Duration(milliseconds: 1489358))]),
        isFalse,
      );
      expect(follow(position: null), isFalse);
      expect(follow(gesture: true), isFalse);
      expect(follow(free: true), isFalse);
      expect(follow(previous: pause), isFalse);
      expect(follow(next: pause.copyWith(version: 210)), isFalse);
      expect(follow(next: pause.copyWith(isPlaying: true)), isFalse);
      expect(follow(next: pause.copyWith(playingMediaId: 'other')), isFalse);
      expect(follow(), isTrue);
    });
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

  group('a delayed play command on a continuous buffer', () {
    final paused = status(
      isPlaying: false,
      currentTime: 82.25,
    ).copyWith(generatedAtMillis: 58000, version: 112);
    final resume = status(currentTime: 82.25)
        .copyWith(generatedAtMillis: 59510, version: 113);
    const at = Duration(milliseconds: 82250);
    const start = Duration(seconds: 80);
    const end = Duration(seconds: 85);
    bool follow({
      SyncTvPlaybackStatus? previous,
      SyncTvPlaybackStatus? next,
      Duration? position = at,
      List<(Duration, Duration)> ranges = const [(start, end)],
      bool deferred = false,
      bool free = false,
      bool gesture = false,
    }) => shouldFollowRoomSeek(
      previous: previous ?? paused,
      next: next ?? resume,
      config: PlaybackModeConfig(freeModeEnabled: free),
      deferDriftSeek: deferred,
      nativeInteractionPending: gesture,
      pausedPosition: position,
      buffered: ranges,
      now: now,
    );

    test('catch up before play once, leaving the fast viewer alone', () async {
      final slow = _FakeSyncPlayer(position: at, isPlaying: false);
      await run(slow, resume, forceSeek: follow());
      expect(slow.ops, ['seek:82740', 'play']);
      slow.position = at;
      await run(slow, resume, forceSeek: follow(previous: resume));
      expect(slow.ops, ['seek:82740', 'play']);
      final prompt = resume.copyWith(generatedAtMillis: 59910);
      final fast = _FakeSyncPlayer(position: at, isPlaying: false);
      await run(fast, prompt, forceSeek: follow(next: prompt));
      expect(fast.ops, ['play']);
      final relaxed = _FakeSyncPlayer(position: at, isPlaying: false);
      await run(
        relaxed,
        resume,
        forceSeek: follow(),
        config: const PlaybackModeConfig(manualSeekDriftThresholdSeconds: .6),
      );
      expect(relaxed.ops, ['play']);
    });

    test('respect the rate, gaps, current source and local controls', () {
      final faster = resume.copyWith(playbackRate: 1.5);
      const gap = Duration(milliseconds: 82500);
      expect(
        follow(
          next: faster,
          ranges: [(start, const Duration(milliseconds: 84485))],
        ),
        isTrue,
      );
      expect(
        follow(
          next: faster,
          ranges: [(start, const Duration(milliseconds: 84484))],
        ),
        isFalse,
      );
      expect(follow(ranges: [(start, gap), (gap, end)]), isFalse);
      expect(follow(position: null), isFalse);
      expect(follow(deferred: true), isFalse);
      expect(follow(gesture: true), isFalse);
      expect(follow(free: true), isFalse);
      expect(follow(previous: resume), isFalse);
      expect(follow(next: resume.copyWith(playingMediaId: 'changed')), isFalse);
      expect(follow(next: resume.copyWith(generatedAtMillis: 57900)), isFalse);
      expect(
        follow(next: resume.copyWith(version: 111, clientOperationId: 'late')),
        isFalse,
      );
      expect(
        follow(next: resume.copyWith(entry: status(live: true).entry)),
        isFalse,
      );
      expect(follow(next: paused.copyWith(version: 113)), isFalse);
    });
  });

  group('a new room rate on a continuous buffer', () {
    final playing = status(currentTime: 20)
        .copyWith(generatedAtMillis: 57800, version: 7);
    final faster = status(
      currentTime: 22,
      playbackRate: 1.5,
    ).copyWith(generatedAtMillis: 59800, version: 8);
    const lagging = Duration(milliseconds: 21700);
    const start = Duration(seconds: 16);
    const end = Duration(seconds: 26);

    bool follow({
      SyncTvPlaybackStatus? previous,
      SyncTvPlaybackStatus? next,
      Duration? position = lagging,
      List<(Duration, Duration)> ranges = const [(start, end)],
      bool deferred = false,
      bool free = false,
      bool gesture = false,
    }) => shouldFollowRoomSeek(
      previous: previous ?? playing,
      next: next ?? faster,
      config: PlaybackModeConfig(freeModeEnabled: free),
      deferDriftSeek: deferred,
      nativeInteractionPending: gesture,
      playingPosition: position,
      buffered: ranges,
      now: now,
    );

    test(
      'speed is applied before a single alignment to the moving clock',
      () async {
        final player = _FakeSyncPlayer(position: lagging, isPlaying: true);
        await run(player, faster, forceSeek: follow());
        expect(player.ops, ['speed:1.5', 'seek:22300']);
        player.position = lagging;
        await run(player, faster, forceSeek: follow(previous: faster));
        expect(player.ops, ['speed:1.5', 'seek:22300']);
      },
    );

    test(
      'small drift, configured tolerance and superseding actions still win',
      () async {
        final close = _FakeSyncPlayer(
          position: const Duration(milliseconds: 22200),
          isPlaying: true,
        );
        await run(close, faster, forceSeek: follow(position: close.position));
        expect(close.ops, ['speed:1.5']);
        final relaxed = _FakeSyncPlayer(position: lagging, isPlaying: true);
        await run(
          relaxed,
          faster,
          forceSeek: follow(),
          config: const PlaybackModeConfig(
            manualSeekDriftThresholdSeconds: 0.8,
          ),
        );
        expect(relaxed.ops, ['speed:1.5']);
        final stale = _FakeSyncPlayer(position: lagging, isPlaying: true)
          ..staleAfterOps = 1;
        await run(stale, faster, forceSeek: follow());
        expect(stale.ops, ['speed:1.5']);
      },
    );

    test(
      'leave one wall-clock second ready beyond the extrapolated target',
      () {
        const gap = Duration(seconds: 22);
        const short = Duration(milliseconds: 23799);
        const enough = Duration(milliseconds: 23800);
        expect(follow(ranges: [(start, gap), (gap, end)]), isFalse);
        expect(follow(ranges: [(start, short)]), isFalse);
        expect(follow(ranges: [(start, enough)]), isTrue);
        expect(follow(ranges: []), isFalse);
        expect(follow(position: null), isFalse);
        expect(follow(deferred: true), isFalse);
        expect(follow(gesture: true), isFalse);
        expect(follow(free: true), isFalse);
      },
    );

    test('reject replay, stale clocks, media changes and ordinary pushes', () {
      expect(follow(previous: faster), isFalse);
      expect(follow(previous: playing.copyWith(isPlaying: false)), isFalse);
      expect(follow(next: faster.copyWith(playbackRate: 1)), isFalse);
      expect(follow(next: faster.copyWith(playingMediaId: 'other')), isFalse);
      expect(follow(next: faster.copyWith(version: 7)), isFalse);
      expect(
        follow(next: faster.copyWith(version: 6, clientOperationId: 'old')),
        isFalse,
      );
      expect(follow(next: faster.copyWith(generatedAtMillis: 57000)), isFalse);
      expect(
        follow(next: faster.copyWith(entry: status(live: true).entry)),
        isFalse,
      );
    });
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

  test('a pending pause ignores the previous clock but permits another viewer to act', () {
    final baseline = status().copyWith(version: 8, clientOperationId: 'before');
    bool isReplay(SyncTvPlaybackStatus next) =>
        replaysPendingPlaybackBaseline(baseline: baseline, next: next);
    expect(isReplay(baseline.copyWith(currentTime: 10.4)), isTrue);
    expect(isReplay(baseline.copyWith(version: 9)), isFalse);
    expect(isReplay(baseline.copyWith(clientOperationId: 'other')), isFalse);
    expect(isReplay(baseline.copyWith(isPlaying: false)), isFalse);
    expect(isReplay(baseline.copyWith(playbackRate: 1.5)), isFalse);
    expect(
      isReplay(
        baseline.copyWith(
          entry: RoomMediaEntry(
            id: 'next',
            name: 'other',
            url: 'https://x/next.mp4',
          ),
        ),
      ),
      isFalse,
    );
    expect(
      replaysPendingPlaybackBaseline(baseline: status(), next: status()),
      isFalse,
    );
    expect(
      replaysPendingPlaybackBaseline(baseline: null, next: baseline),
      isFalse,
    );
  });

  test('only explicit paused commands get the 50 ms frame budget', () async {
    final defaults = PlaybackModeConfig.defaults;
    final paused = defaults.forPausedRoomCommand;
    expect(paused.manualSeekDriftThresholdSeconds, .05);
    expect(defaults.manualSeekDriftThresholdSeconds, .2);
    expect(
      paused.normalized().manualSeekDriftThresholdSeconds,
      PlaybackModeConfig.minManualSeekDriftSeconds,
    );
    for (final gap in [49, 50]) {
      final player = _FakeSyncPlayer(position: const Duration(seconds: 10));
      await run(
        player,
        status(isPlaying: false),
        forceSeek: true,
        config: paused,
        readPausedPosition: () async => Duration(milliseconds: 10000 + gap),
      );
      expect(player.ops, gap == 49 ? isEmpty : equals(['seek:10000']));
    }
  });

  test('explicit pause checks the stopped browser clock once', () async {
    final player = _FakeSyncPlayer(
      isPlaying: true,
      position: const Duration(seconds: 10),
    );
    var reads = 0;
    await run(
      player,
      status(isPlaying: false),
      forceSeek: true,
      config: PlaybackModeConfig.defaults.forPausedRoomCommand,
      readPausedPosition: () async {
        expect(player.isPlaying, isFalse);
        reads++;
        return const Duration(milliseconds: 10098);
      },
    );
    expect(reads, 1);
    expect(player.ops, ['pause', 'seek:10000']);
  });

  test('a superseded pause cannot seek after a late browser clock', () async {
    var current = true;
    final player = _FakeSyncPlayer(
      isPlaying: true,
      position: const Duration(seconds: 11),
    );
    await run(
      player,
      status(isPlaying: false),
      forceSeek: true,
      isCurrentSyncOverride: () => current,
      readPausedPosition: () async {
        current = false;
        return const Duration(seconds: 12);
      },
    );
    expect(player.ops, ['pause']);
  });

  test('a new paused scrub is followed once at web precision', () async {
    final previous = status(isPlaying: false).copyWith(version: 7);
    final next = previous.copyWith(currentTime: 10.15, version: 8);
    final config = PlaybackModeConfig.defaults.forPausedRoomCommand;
    final player = _FakeSyncPlayer(position: const Duration(seconds: 10));
    bool follow(SyncTvPlaybackStatus prior) => shouldFollowRoomSeek(
      previous: prior,
      next: next,
      config: config,
      deferDriftSeek: false,
      nativeInteractionPending: false,
    );
    expect(follow(previous), isTrue);
    await run(player, next, config: config, forceSeek: follow(previous));
    expect(follow(next), isFalse);
    await run(player, next, config: config, forceSeek: follow(next));
    expect(player.ops, ['seek:10150']);
    expect(PlaybackModeConfig.defaults.manualSeekDriftThresholdSeconds, 0.2);

    const custom = PlaybackModeConfig(manualSeekDriftThresholdSeconds: 0.5);
    const free = PlaybackModeConfig(freeModeEnabled: true);
    expect(custom.forPausedRoomCommand, same(custom));
    expect(free.forPausedRoomCommand, same(free));
  });

  test(
    'paused remote seeks use the manual threshold once per command',
    () async {
      final player = _FakeSyncPlayer(
        position: const Duration(milliseconds: 80300),
      );
      var previous = status(
        isPlaying: false,
        currentTime: 80.30,
      ).copyWith(version: 1, playingMediaId: 'episode');
      bool follow(SyncTvPlaybackStatus next, {bool free = false}) =>
          shouldFollowRoomSeek(
            previous: previous,
            next: next,
            config: PlaybackModeConfig(freeModeEnabled: free),
            deferDriftSeek: false,
            nativeInteractionPending: false,
          );

      final forward = previous.copyWith(
        version: 2,
        currentTime: 81.05,
        clientOperationId: 'forward',
      );
      expect(follow(forward, free: true), isFalse);
      expect(follow(forward.copyWith(playingMediaId: 'other')), isFalse);
      expect(follow(forward.copyWith(currentTime: 80.45)), isFalse);
      expect(
        follow(forward.copyWith(currentTime: 80.30, playbackRate: 1.5)),
        isFalse,
      );
      expect(follow(forward.copyWith(isPlaying: true)), isFalse);
      await run(player, forward, forceSeek: follow(forward));
      expect(player.ops, ['seek:81050']);
      previous = forward;
      expect(follow(forward.copyWith(currentTime: 81.65)), isFalse);
      final backward = forward.copyWith(
        version: 3,
        currentTime: 80.45,
        clientOperationId: 'backward',
      );
      await run(player, backward, forceSeek: follow(backward));
      expect(player.ops, ['seek:81050', 'seek:80450']);
      expect(player.isPlaying, isFalse);
    },
  );

  test(
    'a combined pause and small jump aligns both sides of an outage',
    () async {
      final before = status(currentTime: 80.30).copyWith(version: 1);
      final paused = before.copyWith(
        isPlaying: false,
        currentTime: 81.05,
        version: 2,
      );
      for (final recovered in [false, true]) {
        final player = _FakeSyncPlayer(
          isPlaying: true,
          position: const Duration(milliseconds: 80300),
        );
        final follow = shouldFollowRoomSeek(
          previous: before,
          next: paused,
          config: PlaybackModeConfig.defaults,
          deferDriftSeek: false,
          nativeInteractionPending: false,
          recoveredRoomClock: recovered,
        );
        await run(player, paused, forceSeek: follow);
        await run(player, paused);
        expect(player.ops, ['pause', 'seek:81050']);
      }
    },
  );

  test('playing viewers keep drift tolerance outside waits and gestures', () {
    final previous = status(currentTime: 12).copyWith(version: 1);
    final next = previous.copyWith(currentTime: 12.75, version: 2);
    bool follow({bool waiting = false, bool gesture = false}) =>
        shouldFollowRoomSeek(
          previous: previous,
          next: next,
          config: PlaybackModeConfig.defaults,
          deferDriftSeek: waiting,
          nativeInteractionPending: gesture,
        );
    expect(follow(), isFalse);
    expect(follow(waiting: true), isTrue);
    expect(follow(gesture: true), isTrue);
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
