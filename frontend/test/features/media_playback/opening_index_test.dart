import 'dart:async';

import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/features/media_playback/opening_index.dart';

void main() {
  for (final deadline in [20, 28, 60]) {
    test('only recent index delivery extends opening to $deadline seconds', () {
      fakeAsync((time) {
        final opening = Completer<void>();
        Object? failure;
        var bytes = 4096;
        waitForOpeningIndex(opening.future, () => bytes).catchError((
          Object error,
        ) {
          failure = error;
        });
        for (var second = 1; second <= deadline; second++) {
          if (second <= deadline - 8 || deadline == 60) bytes += 1024;
          expect(failure, isNull);
          time.elapse(const Duration(seconds: 1));
        }
        expect(failure, isA<TimeoutException>());
        expect(time.nonPeriodicTimerCount, 0);
        opening.complete();
        time.flushMicrotasks();
      });
    });
  }

  for (final second in [2, 19, 21, 44, 59]) {
    test('original open can finish at $second seconds without restarting', () {
      fakeAsync((time) {
        final opening = Completer<void>();
        var complete = false;
        waitForOpeningIndex(
          opening.future,
          () => time.elapsed.inSeconds * 32768,
        ).then((_) => complete = true);
        time.elapse(Duration(seconds: second));
        expect(complete, isFalse);
        opening.complete();
        time.flushMicrotasks();
        expect(complete, isTrue);
        expect(time.nonPeriodicTimerCount, 0);
      });
    });
  }

  test('losing the grant during an extension surfaces the original error', () {
    fakeAsync((time) {
      final opening = Completer<void>();
      Object? failure;
      waitForOpeningIndex(
        opening.future,
        () => time.elapsed.inSeconds * 32768,
      ).catchError((Object error) {
        failure = error;
      });
      time.elapse(const Duration(seconds: 23));
      final denied = StateError('denied');
      opening.completeError(denied);
      time.flushMicrotasks();
      expect(failure, same(denied));
      expect(time.nonPeriodicTimerCount, 0);
    });
  });
}
