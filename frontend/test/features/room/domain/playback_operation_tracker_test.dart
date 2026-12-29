import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/features/room/domain/playback_operation_tracker.dart';

void main() {
  test('only the current request can suppress a recent replay', () {
    final tracker = PlaybackOperationTracker<String>();
    final now = DateTime.utc(2026);
    tracker.remember('one', 'server', now: now);
    expect(tracker.recentBaseline('other', now: now), isNull);
    expect(tracker.recentBaseline('one', now: now), 'server');
    tracker.remember('two', 'one', now: now);
    expect(tracker.recentBaseline('one', now: now), isNull);
    tracker.acknowledge('one', 'confirmed', now: now);
    expect(tracker.recentBaseline('two', now: now), 'confirmed');
    tracker.reject('two', now: now);
    expect(tracker.recentBaseline('two', now: now), isNull);
    tracker.remember('three', 'confirmed', now: now);
    tracker.acknowledge('three', 'new', now: now);
    expect(tracker.recentBaseline('three', now: now), isNull);
    tracker.remember('four', 'new', now: now);
    expect(
      tracker.recentBaseline('four', now: now.add(const Duration(seconds: 2))),
      isNull,
    );
  });

  test('latest rejected operation restores its previous state', () {
    final tracker = PlaybackOperationTracker<String>();
    tracker.remember('a', 'server');

    final result = tracker.reject('a');

    expect(result.handled, isTrue);
    expect(result.stateToApply, 'server');
  });

  test('earlier rejection updates latest operation rollback baseline', () {
    final tracker = PlaybackOperationTracker<String>();
    tracker.remember('a', 'server');
    tracker.remember('b', 'optimistic-a');

    expect(tracker.reject('a').stateToApply, isNull);
    expect(tracker.reject('b').stateToApply, 'server');
  });

  test('earlier acknowledgement becomes latest rollback baseline', () {
    final tracker = PlaybackOperationTracker<String>();
    tracker.remember('a', 'server');
    tracker.remember('b', 'optimistic-a');

    expect(tracker.acknowledge('a', 'authoritative-a').stateToApply, isNull);
    expect(tracker.reject('b').stateToApply, 'authoritative-a');
  });

  test('duplicate acknowledgement is handled without reapplying old state', () {
    final tracker = PlaybackOperationTracker<String>();
    tracker.remember('a', 'server');

    expect(
      tracker.acknowledge('a', 'authoritative-a').stateToApply,
      'authoritative-a',
    );
    final duplicate = tracker.acknowledge('a', 'stale-a');
    expect(duplicate.handled, isTrue);
    expect(duplicate.stateToApply, isNull);
  });
}
