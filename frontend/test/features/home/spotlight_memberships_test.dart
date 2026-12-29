import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/contracts/public_models.dart';
import 'package:synctv_app/features/home/data/spotlight_memberships.dart';

void main() {
  const first = RoomsPage(rooms: [], total: 0, page: 1, pageSize: 12);
  const second = RoomsPage(rooms: [], total: 0, page: 2, pageSize: 12);

  test('concurrent cards share a read but later checks fetch again', () async {
    var reads = 0;
    final response = Completer<RoomsPage>();
    final memberships = SpotlightMemberships((page) {
      reads++;
      return response.future;
    });
    final requests = List.generate(8, (_) => memberships.page(1));
    expect(reads, 1);
    response.complete(first);
    expect(await Future.wait(requests), everyElement(same(first)));
    await memberships.page(1);
    expect(reads, 2);
  });

  test('new sessions and other pages never join an outstanding read', () async {
    final pending = Completer<RoomsPage>();
    final a = SpotlightMemberships(
      (page) => page == 1 ? pending.future : Future.value(second),
    );
    final b = SpotlightMemberships((_) async => first);
    final old = a.page(1);
    expect(await b.page(1), same(first));
    expect(await a.page(2), same(second));
    expect(pending.isCompleted, isFalse);
    pending.complete(first);
    await old;
  });

  test('failed refreshes never satisfy a later permission check', () async {
    var reads = 0;
    final memberships = SpotlightMemberships((_) {
      if (++reads == 1) throw StateError('signed out');
      if (reads == 2) return Future.error(StateError('denied'));
      return Future.value(first);
    });
    await expectLater(memberships.page(1), throwsStateError);
    await expectLater(memberships.page(1), throwsStateError);
    expect(await memberships.page(1), same(first));
  });

  testWidgets('a late reply cannot remove a replacement read', (tester) async {
    final old = Completer<RoomsPage>();
    final fresh = Completer<RoomsPage>();
    var reads = 0;
    final memberships = SpotlightMemberships(
      (_) => ++reads == 1 ? old.future : fresh.future,
    );
    final expired = expectLater(
      memberships.page(1),
      throwsA(isA<TimeoutException>()),
    );
    await tester.pump(const Duration(seconds: 8));
    await expired;
    final current = memberships.page(1);
    old.complete(first);
    await tester.pump();
    expect(memberships.page(1), same(current));
    fresh.complete(first);
    expect(await current, same(first));
    expect(reads, 2);
  });
}
