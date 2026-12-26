import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/contracts/account_models.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/features/home/application/spotlight_session.dart';
import 'package:synctv_app/features/home/presentation/home_view.dart';
import 'package:synctv_app/features/home/showcase/home_showcase.dart';
import 'package:synctv_app/src/generated/proto/client.pbenum.dart';
import 'package:synctv_app/src/generated/proto/common.pbenum.dart';

void main() {
  const user = 'showcase-user';
  SyncTvRoom room(int index, {bool shared = false}) => SyncTvRoom(
    roomId: 'room_$index',
    roomName: 'Cinema $index',
    creatorId: user,
    joined: true,
    onlineMemberCount: 1,
    isPublic: shared,
    hasExplicitVisibility: true,
    status: RoomStatus.ROOM_STATUS_ACTIVE,
    availability: ResourceAvailability.RESOURCE_AVAILABILITY_AVAILABLE,
    discoveryAccess: RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_ENTER,
  );

  late StreamController<PlaybackNotice> public;
  late StreamController<PlaybackNotice> member;
  late List<String> opened;
  late List<String> checks;
  late Set<String> denied;
  late Set<String> offline;
  late Set<String> active;
  late int peak;
  late SpotlightSession session;

  SpotlightSession source({
    SpotlightSession? private,
    String account = user,
    int generation = 1,
    String endpoint = 'https://example.test',
    bool current = true,
  }) => SpotlightSession(
    server: Uri.parse(endpoint),
    generation: generation,
    userId: account,
    memberOnly: private == null,
    memberSession: private,
    isCurrent: () => current,
    checkAccess: (id) async {
      checks.add(id);
      if (offline.contains(id)) throw TimeoutException('offline');
      return !denied.contains(id);
    },
    watchState: (id) {
      opened.add(id);
      final stream = private == null ? member.stream : public.stream;
      return Stream.multi((controller) {
        active.add(id);
        if (active.length > peak) peak = active.length;
        final subscription = stream.listen(controller.addSync);
        controller.onCancel = () {
          active.remove(id);
          return subscription.cancel();
        };
      });
    },
    watchPlayback: (_) => throw StateError('Unexpected playback read'),
    getMedia: (_, _) => throw StateError('Unexpected media read'),
    poster: (_) => throw StateError('Unexpected poster read'),
  );

  setUp(() {
    public = StreamController<PlaybackNotice>.broadcast();
    member = StreamController<PlaybackNotice>.broadcast();
    opened = [];
    checks = [];
    denied = {};
    offline = {};
    active = {};
    peak = 0;
    session = source(private: source());
  });
  tearDown(() async {
    await public.close();
    await member.close();
  });

  Widget home({
    required List<SyncTvRoom> joined,
    List<SyncTvRoom> featured = const [],
    bool signedIn = true,
    bool loading = false,
  }) => HomeShowcaseApp(
    state: HomeViewState(
      identity: signedIn
          ? const AccountSessionIdentity()
          : const AnonymousSessionIdentity(),
      currentUser: homeShowcaseState().currentUser,
      hasServer: true,
      isLoading: loading,
      isLoadingTaxonomy: false,
      rooms: const [],
      featuredRooms: featured,
      joinedRooms: joined,
      categories: const [],
      totalRooms: 0,
      page: 1,
      pageCount: 1,
      selectedCategoryId: '',
      selectedLabelCount: 0,
      favoriteRoomIdsInFlight: const {},
      spotlightSession: session,
    ),
  );

  testWidgets('private preview is restricted to the signed-in member view', (
    tester,
  ) async {
    final private = room(1);
    await tester.pumpWidget(home(joined: [private]));
    await tester.pumpAndSettle();
    expect(public.hasListener, isFalse);
    expect(member.hasListener, isTrue);
    await tester.pumpWidget(home(joined: [private], signedIn: false));
    expect(member.hasListener, isFalse);
    await tester.pumpWidget(home(joined: [private], loading: true));
    await tester.pumpWidget(home(joined: [private], featured: [private]));
    await tester.pumpAndSettle();
    expect(member.hasListener, isFalse);
    expect(public.hasListener, isFalse);
    expect(opened, ['room_1']);
  });

  testWidgets('the lead and member rail share two watch slots', (tester) async {
    final first = room(1, shared: true);
    await tester.pumpWidget(
      home(joined: [first, room(2), room(3), room(4)], featured: [first]),
    );
    await tester.pumpAndSettle();
    expect(public.hasListener, isTrue);
    expect(member.hasListener, isTrue);
    expect(opened, ['room_1', 'room_2']);
    await tester.pumpWidget(const SizedBox());
    expect(public.hasListener, isFalse);
    expect(member.hasListener, isFalse);
  });

  testWidgets('unjoined leads leave both preview slots to member rooms', (
    tester,
  ) async {
    final leads = [
      for (var i = 1; i <= 2; i++)
        room(i, shared: true).copyWith(joined: false),
    ];
    await tester.pumpWidget(
      home(
        featured: leads,
        joined: [
          for (var i = 3; i <= 5; i++) room(i).copyWith(onlineMemberCount: 0),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(public.hasListener, isFalse);
    expect(opened, ['room_3', 'room_4']);
  });

  testWidgets('an inaccessible card does not consume a preview slot', (
    tester,
  ) async {
    await tester.pumpWidget(
      home(joined: [room(1).copyWith(isBanned: true), room(2), room(3)]),
    );
    await tester.pumpAndSettle();
    expect(opened, ['room_2', 'room_3']);
  });

  testWidgets(
    'fresh denial reallocates a stale slot once, without retrying access',
    (tester) async {
      denied.add('room_1');
      await tester.pumpWidget(
        home(joined: [room(1), room(2), room(3), room(4)]),
      );
      await tester.pumpAndSettle();
      expect(opened, ['room_2', 'room_3']);
      expect(peak, 2);
      await tester.pump(const Duration(minutes: 5));
      expect(checks.where((id) => id == 'room_1'), hasLength(1));
      await tester.pumpWidget(const SizedBox());
      expect(active, isEmpty);
    },
  );

  testWidgets(
    'a disconnected card yields to the next room after three retries',
    (tester) async {
      offline.add('room_1');
      await tester.pumpWidget(home(joined: [room(1), room(2), room(3)]));
      await tester.pumpAndSettle();
      expect(active, {'room_2'});
      for (final seconds in [10, 45, 120]) {
        await tester.pump(Duration(seconds: seconds));
        await tester.pumpAndSettle();
      }
      expect(active, {'room_2', 'room_3'});
      offline.clear();
      await tester.pump(const Duration(minutes: 30));
      await tester.pumpAndSettle();
      expect(checks.where((id) => id == 'room_1'), hasLength(4));
      expect(opened, ['room_2', 'room_3']);
      expect(peak, 2);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'a fully offline rail keeps slow retries and resumes without cycling',
    (tester) async {
      offline.addAll(['room_1', 'room_2', 'room_3']);
      await tester.pumpWidget(home(joined: [room(1), room(2), room(3)]));
      await tester.pumpAndSettle();
      for (final seconds in [10, 45, 120, 10, 45, 120]) {
        await tester.pump(Duration(seconds: seconds));
        await tester.pumpAndSettle();
      }
      expect(active, isEmpty);
      for (final id in offline) {
        expect(checks.where((room) => room == id), hasLength(4));
      }
      await tester.pump(const Duration(minutes: 5));
      await tester.pumpAndSettle();
      expect(checks, hasLength(14));
      offline.clear();
      // Room 3 only got a slot after the first retry sequence, so the
      // remaining timers should resume independently, 175 seconds apart.
      await tester.pump(const Duration(minutes: 6));
      expect(opened, isEmpty);
      await tester.pump(const Duration(minutes: 2));
      expect(opened, ['room_2']);
      await tester.pump(const Duration(minutes: 2, seconds: 1));
      await tester.pumpAndSettle();
      expect(active, {'room_2', 'room_3'});
      expect(opened, hasLength(2));
      expect(peak, 2);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'a private lead rejected by the public check releases its slot to the rail',
    (tester) async {
      final first = room(1, shared: true);
      await tester.pumpWidget(
        home(joined: [first, room(2), room(3), room(4)], featured: [first]),
      );
      await tester.pumpAndSettle();
      expect(active, {'room_1', 'room_2'});
      denied.add('room_1');
      await tester.pump(const Duration(seconds: 45));
      await tester.pumpAndSettle();
      expect(active, {'room_2', 'room_3'});
      expect(public.hasListener, isFalse);
      expect(peak, 2);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'a phone transfers the lead slot on scroll and restores it on return',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(390, 330));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final first = room(1, shared: true);
      await tester.pumpWidget(
        home(joined: [first, room(2), room(3), room(4)], featured: [first]),
      );
      await tester.pumpAndSettle();
      expect(active, {'room_1', 'room_2'});
      final feed = find.byWidgetPredicate(
        (widget) =>
            widget is Scrollable && widget.axisDirection == AxisDirection.down,
      );
      final position = tester.state<ScrollableState>(feed.first).position;
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      expect(active, {'room_2', 'room_3'});
      expect(peak, 2);
      position.jumpTo(0);
      await tester.pumpAndSettle();
      expect(active, {'room_1', 'room_2'});
      expect(peak, 2);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'a long member rail only opens the settled pair after scrolling',
    (tester) async {
      await tester.pumpWidget(
        home(joined: [for (var i = 1; i <= 12; i++) room(i)]),
      );
      await tester.pumpAndSettle();
      expect(opened, ['room_1', 'room_2']);
      final rail = find.ancestor(
        of: find.text('Cinema 1'),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is Scrollable &&
              widget.axisDirection == AxisDirection.right,
        ),
      );
      final position = tester.state<ScrollableState>(rail).position;
      unawaited(
        position.animateTo(
          4 * 276,
          duration: const Duration(milliseconds: 400),
          curve: Curves.linear,
        ),
      );
      await tester.pumpAndSettle();
      expect(opened, ['room_1', 'room_2', 'room_5', 'room_6']);
      expect(active, {'room_5', 'room_6'});
      expect(peak, 2);
      position.jumpTo(0);
      await tester.pumpAndSettle();
      expect(active, {'room_1', 'room_2'});
      expect(peak, 2);
      position.jumpTo(position.maxScrollExtent);
      await tester.pumpAndSettle();
      await tester.pumpWidget(home(joined: [room(1), room(2), room(3)]));
      await tester.pumpAndSettle();
      expect(active, {'room_1', 'room_2'});
      expect(peak, 2);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('stale or mismatched member sessions never open a watch', (
    tester,
  ) async {
    final private = room(1);
    for (final stale in [
      source(account: 'other'),
      source(generation: 2),
      source(endpoint: 'https://other.example.test'),
      source(current: false),
    ]) {
      session = source(private: stale);
      await tester.pumpWidget(home(joined: [private]));
      await tester.pumpAndSettle();
      expect(opened, isEmpty);
    }
  });
}
