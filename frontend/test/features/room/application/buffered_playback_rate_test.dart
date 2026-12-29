@TestOn('vm')
library;

import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/features/room/application/buffered_playback_rate.dart';
import 'package:synctv_app/features/room/domain/playback_sync_target.dart';
import 'package:video_player/video_player.dart';

final class _Player extends VideoPlayerController {
  _Player() : super.networkUrl(Uri.parse('https://example.com/test')) {
    value = VideoPlayerValue(
      duration: const Duration(minutes: 2),
      isPlaying: true,
      isInitialized: true,
      position: const Duration(seconds: 9),
      buffered: [DurationRange(Duration.zero, const Duration(seconds: 20))],
    );
  }

  Completer<Duration?>? pending;

  @override
  Future<Duration?> get position =>
      pending?.future ?? Future.value(const Duration(seconds: 10));
}

void main() {
  group('BufferedRateAdjustment', () {
    BufferedRateAdjustment? plan(
      double seconds, {
      double rate = 1,
      int end = 15000,
      bool ending = false,
    }) => BufferedRateAdjustment.plan(
      position: const Duration(seconds: 10),
      target: PlaybackSyncTarget(positionSeconds: seconds, isAtEnd: ending),
      playbackRate: rate,
      buffered: [(Duration.zero, Duration(milliseconds: end))],
    );
    test('small errors do not require decoding another GOP', () {
      expect(plan(10.05)!.duration, Duration.zero);
      expect(plan(10.22)!.rate, closeTo(1.08, .0001));
      expect(plan(9.67)!.rate, closeTo(.92, .0001));
      final fast = plan(10.74, rate: 1.5)!;
      expect(fast.rate, closeTo(1.62, .0001));
      expect(fast.duration, const Duration(seconds: 5));
    });
    test(
      'large gaps, short buffers, end and invalid clocks defer to normal sync',
      () {
        expect(plan(10.51), isNull);
        expect(plan(10.75, rate: 1.5, end: 12249), isNull);
        expect(plan(10.75, rate: 1.5, end: 12250), isNotNull);
        expect(plan(10.1, ending: true), isNull);
        expect(plan(double.nan), isNull);
        expect(plan(10.1, rate: double.infinity), isNull);
      },
    );
  });

  group('BufferedPlaybackRate', () {
    late _Player player;
    late List<double> rates;
    late BufferedPlaybackRate adjust;
    void start() => adjust.measureAfterStart(
      controller: player,
      setLocalRate: (r) async {
        rates.add(r);
      },
      roomRate: 1,
      isCurrent: () => true,
      target: () => const PlaybackSyncTarget(positionSeconds: 10.3),
    );
    setUp(() {
      player = _Player();
      rates = [];
      adjust = BufferedPlaybackRate();
    });
    test(
      'uses the actual clock and restores once without changing the UI rate',
      () {
        fakeAsync((time) {
          start();
          time.elapse(const Duration(milliseconds: 500));
          expect(rates, [1.08]);
          expect(player.value.playbackSpeed, 1);
          time.elapse(const Duration(seconds: 6));
          adjust.cancel();
          expect(rates, [1.08, 1]);
        });
      },
    );
    test('a manual rate change wins over the scheduled restoration', () {
      fakeAsync((time) {
        start();
        time.elapse(const Duration(milliseconds: 500));
        player.value = player.value.copyWith(playbackSpeed: 1.5);
        adjust.cancel();
        time.elapse(const Duration(seconds: 6));
        expect(rates, [1.08]);
      });
    });
    test(
      'a new command cancels the old clock read before it can change speed',
      () {
        fakeAsync((time) {
          player.pending = Completer<Duration?>();
          start();
          time.elapse(const Duration(milliseconds: 500));
          adjust.cancel();
          player.pending!.complete(const Duration(seconds: 10));
          time.elapse(const Duration(seconds: 6));
          expect(rates, isEmpty);
        });
      },
    );
    test('buffering or pause prevents a correction', () {
      fakeAsync((time) {
        start();
        player.value = player.value.copyWith(isBuffering: true);
        time.elapse(const Duration(milliseconds: 500));
        start();
        player.value = player.value.copyWith(
          isBuffering: false,
          isPlaying: false,
        );
        time.elapse(const Duration(seconds: 6));
        expect(rates, isEmpty);
      });
    });
  });
}
