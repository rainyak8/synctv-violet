import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/contracts/account_models.dart';
import 'package:synctv_app/contracts/room_management_models.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/features/home/application/spotlight_session.dart';
import 'package:synctv_app/features/home/presentation/home_view.dart';
import 'package:synctv_app/features/home/presentation/widgets/cinema_room_card.dart';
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
    bool multiplexed = false,
  }) => SpotlightSession(
    multiplexed: multiplexed,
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
    List<SyncTvRoom> rooms = const [],
    bool signedIn = true,
    bool loading = false,
    bool filtered = false,
  }) => HomeShowcaseApp(
    state: HomeViewState(
      identity: signedIn
          ? const AccountSessionIdentity()
          : const AnonymousSessionIdentity(),
      currentUser: homeShowcaseState().currentUser,
      hasServer: true,
      isLoading: loading,
      isLoadingTaxonomy: false,
      rooms: rooms,
      featuredRooms: featured,
      joinedRooms: joined,
      categories: const [],
      totalRooms: rooms.length,
      page: 1,
      pageCount: 1,
      selectedCategoryId: filtered ? 'animation' : '',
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

  testWidgets('a visible search hit requires independent public membership', (
    tester,
  ) async {
    final shared = room(1, shared: true);
    final private = room(2);
    final unconfirmed = room(3, shared: true);
    Widget search({bool signedIn = true}) => home(
      joined: [shared, private],
      rooms: [shared, private, unconfirmed],
      filtered: true,
      signedIn: signedIn,
    );
    await tester.pumpWidget(search());
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(checks, ['room_1']);
    expect(public.hasListener, isTrue);
    expect(member.hasListener, isFalse);
    await tester.pumpWidget(search(signedIn: false));
    await tester.pumpAndSettle();
    expect(active, isEmpty);
    expect(public.hasListener, isFalse);
  });

  testWidgets('passing over results does not open a late authenticated watch', (
    tester,
  ) async {
    final catalog = [for (var i = 1; i <= 20; i++) room(i, shared: true)];
    await tester.pumpWidget(
      home(joined: catalog, rooms: catalog, filtered: true),
    );
    await tester.pump(const Duration(milliseconds: 50));
    expect(checks, isEmpty);
    await tester.pumpWidget(home(joined: [], rooms: [], signedIn: false));
    await tester.pump(const Duration(seconds: 1));
    expect(checks, isEmpty);
    expect(active, isEmpty);
  });

  testWidgets('two placements for a public room share one live watch', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1200, 960));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final first = room(1, shared: true);
    await tester.pumpWidget(
      home(joined: [first], rooms: [room(1, shared: true), room(2), room(3)]),
    );
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 220));
    expect(find.text('Cinema 1'), findsNWidgets(2));
    expect(opened, ['room_1']);
    expect(checks, ['room_1']);
    await tester.pumpWidget(const SizedBox());
    expect(active, isEmpty);
    expect(public.hasListener, isFalse);
  });

  testWidgets('a scrolled search watches only the settled, visible rows', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(390, 700));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final catalog = [for (var i = 1; i <= 20; i++) room(i, shared: true)];
    await tester.pumpWidget(
      home(joined: catalog, rooms: catalog, filtered: true),
    );
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(active, {'room_1', 'room_2'});
    final vertical = find.byWidgetPredicate(
      (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
    );
    final position = tester.state<ScrollableState>(vertical.first).position;
    position.jumpTo(1450);
    await tester.pump();
    position.jumpTo(position.maxScrollExtent);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pumpAndSettle();
    expect(peak, 2);
    expect(checks, hasLength(4));
    expect(active, hasLength(2));
    for (final id in active) {
      final card = find.text('Cinema ${id.substring(5)}');
      expect(tester.getRect(card).top, lessThan(700));
    }
    await tester.pumpWidget(const SizedBox());
    expect(active, isEmpty);
  });

  testWidgets('reading room details keeps the same preview subscription', (
    tester,
  ) async {
    final lead = room(
      1,
      shared: true,
    ).copyWith(description: 'Our weekly screening. ' * 40);
    await tester.pumpWidget(home(joined: [lead], featured: [lead]));
    await tester.pumpAndSettle();
    expect(public.hasListener, isTrue);
    final initialChecks = checks.length;
    for (var i = 0; i < 3; i++) {
      await tester.tap(find.byIcon(Icons.info_outline_rounded));
      await tester.pumpAndSettle();
      expect(public.hasListener, isTrue);
      await tester.tap(find.byIcon(Icons.close_rounded));
      await tester.pumpAndSettle();
    }
    expect(opened, ['room_1']);
    expect(checks, hasLength(initialChecks));
    expect(member.hasListener, isFalse);
    await tester.pumpWidget(const SizedBox());
    expect(public.hasListener, isFalse);
  });

  testWidgets('a quiet home keeps the last accessible visit on stage', (
    tester,
  ) async {
    final recent = [
      for (final index in [3, 2, 1, 4])
        room(index).copyWith(onlineMemberCount: 0),
    ];
    final hero = find.byWidgetPredicate(
      (widget) => widget is CinemaRoomCard && widget.spotlight,
    );
    await tester.pumpWidget(home(joined: recent));
    await tester.pumpAndSettle();
    expect(tester.widget<CinemaRoomCard>(hero).roomName, 'Cinema 3');
    expect(opened, ['room_3', 'room_2']);
    expect(public.hasListener, isFalse);
    await tester.pumpWidget(
      home(
        joined: [
          recent.first.copyWith(creatorBlocked: true),
          ...recent.skip(1),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.widget<CinemaRoomCard>(hero).roomName, 'Cinema 2');
    expect(active.contains('room_3'), isFalse);
    await tester.pumpWidget(home(joined: recent, filtered: true));
    await tester.pumpAndSettle();
    expect(hero, findsNothing);
    expect(member.hasListener, isFalse);
    await tester.pumpWidget(home(joined: recent, signedIn: false));
    await tester.pumpAndSettle();
    expect(hero, findsNothing);
    expect(member.hasListener, isFalse);
  });

  testWidgets('the visible rail fills in pairs and releases on account exit', (
    tester,
  ) async {
    addTearDown(tester.view.reset);
    tester.view
      ..physicalSize = const Size(1440, 900)
      ..devicePixelRatio = 1;
    final rooms = [for (var i = 1; i <= 9; i++) room(i)];
    await tester.pumpWidget(home(joined: rooms));
    await tester.pumpAndSettle();
    expect(opened, ['room_1', 'room_2']);
    member.add(const RoomResourceChanged<SyncTvPlaybackStatus>(version: '1'));
    await tester.pumpAndSettle();
    expect(opened, ['room_1', 'room_2', 'room_3', 'room_4']);
    member.add(const RoomResourceChanged<SyncTvPlaybackStatus>(version: '2'));
    await tester.pumpAndSettle();
    expect(peak, 4);
    expect(opened.length, 4);
    await tester.pumpWidget(home(joined: rooms, signedIn: false));
    await tester.pumpAndSettle();
    expect(member.hasListener, isFalse);
    await tester.pumpWidget(home(joined: rooms));
    await tester.pumpAndSettle();
    expect(opened.skip(4), ['room_1', 'room_2']);
  });

  testWidgets('a multiplexed session fills the row beside a quiet hero', (
    tester,
  ) async {
    addTearDown(tester.view.reset);
    tester.view
      ..physicalSize = const Size(1440, 900)
      ..devicePixelRatio = 1;
    session = source(private: source(multiplexed: true), multiplexed: true);
    final rooms = [
      for (var i = 1; i <= 8; i++) room(i).copyWith(onlineMemberCount: 0),
    ];
    await tester.pumpWidget(home(joined: rooms));
    await tester.pumpAndSettle();
    expect(opened.length, 2);
    for (var batch = 1; batch <= 3; batch++) {
      member.add(RoomResourceChanged<SyncTvPlaybackStatus>(version: '$batch'));
      await tester.pumpAndSettle();
      expect(opened.length, batch == 1 ? 4 : 5);
    }
    expect(active, {'room_1', 'room_2', 'room_3', 'room_4', 'room_5'});
    expect(public.hasListener, isFalse);
  });

  testWidgets('recent favorites filter restores all rooms on last removal', (
    tester,
  ) async {
    final recent = [
      room(1),
      room(2),
      room(3).copyWith(isFavorite: true),
      room(4),
    ];
    await tester.pumpWidget(home(joined: recent));
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.bookmarks_outlined));
    await tester.pumpAndSettle();
    expect(find.text('Cinema 3'), findsOneWidget);
    expect(find.text('Cinema 1'), findsNothing);
    expect(active, {'room_3'});
    await tester.pumpWidget(home(joined: [room(1), room(2), room(3), room(4)]));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.bookmarks_rounded), findsNothing);
    expect(find.text('Cinema 1'), findsOneWidget);
    expect(active, {'room_1', 'room_2'});
    expect(tester.takeException(), isNull);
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

  for (final size in const [Size(390, 844), Size(1366, 768)]) {
    testWidgets('deep scroll releases both previews across refresh at $size', (
      tester,
    ) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final lead = room(1, shared: true);
      final joined = [lead, room(2), room(3), room(4)];
      final catalog = [for (int i = 5; i <= 96; i++) room(i, shared: true)];
      Widget feed({bool loading = false}) => home(
        joined: joined,
        featured: [lead],
        rooms: catalog,
        loading: loading,
      );
      await tester.pumpWidget(feed());
      await tester.pumpAndSettle();
      expect(active, {'room_1', 'room_2'});
      final vertical = find.byWidgetPredicate(
        (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
      );
      final position = tester.state<ScrollableState>(vertical.first).position;
      position.jumpTo(1700);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(active, isEmpty);
      expect(opened, ['room_1', 'room_2']);
      await tester.pumpWidget(feed(loading: true));
      await tester.pumpWidget(feed());
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pumpAndSettle();
      expect(active, isEmpty);
      expect(checks, ['room_1', 'room_2']);
      position.jumpTo(0);
      await tester.pumpAndSettle();
      expect(active, {'room_1', 'room_2'});
      expect(checks, ['room_1', 'room_2', 'room_1', 'room_2']);
      expect(peak, 2);
      await tester.pumpWidget(const SizedBox());
      expect(active, isEmpty);
    });
  }

  testWidgets('brief scroll away keeps the same two authorized previews', (
    tester,
  ) async {
    final lead = room(1, shared: true);
    await tester.pumpWidget(
      home(
        joined: [lead, room(2), room(3)],
        featured: [lead],
        rooms: [for (int i = 4; i <= 40; i++) room(i, shared: true)],
      ),
    );
    await tester.pumpAndSettle();
    final vertical = find.byWidgetPredicate(
      (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
    );
    final position = tester.state<ScrollableState>(vertical.first).position;
    for (int i = 0; i < 3; i++) {
      position.jumpTo(1600);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));
      position.jumpTo(0);
      await tester.pump();
    }
    for (final target in [1720.0, 0.0]) {
      unawaited(
        position.animateTo(
          target,
          duration: const Duration(milliseconds: 620),
          curve: Curves.linear,
        ),
      );
      await tester.pump();
      for (int i = 0; i < 31; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pump(const Duration(milliseconds: 275));
    }
    await tester.pump(const Duration(seconds: 1));
    expect(checks, ['room_1', 'room_2']);
    expect(opened, checks);
    expect(active, {'room_1', 'room_2'});
    expect(peak, 2);
    await tester.pumpWidget(const SizedBox());
  });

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

  Future<ScrollPosition> browseQuickly(WidgetTester tester) async {
    await tester.pumpWidget(
      home(joined: [for (var i = 1; i <= 28; i++) room(i)]),
    );
    await tester.pumpAndSettle();
    final rail = find.ancestor(
      of: find.text('Cinema 1'),
      matching: find.byWidgetPredicate(
        (widget) =>
            widget is Scrollable && widget.axisDirection == AxisDirection.right,
      ),
    );
    final position = tester.state<ScrollableState>(rail).position;
    for (var page = 1; page <= 5; page++) {
      await tester.pump(const Duration(milliseconds: 250));
      position.jumpTo(276.0 * page * 2);
      await tester.pump();
    }
    expect(checks, hasLength(6));
    expect(active, isEmpty);
    expect(peak, 2);
    return position;
  }

  testWidgets('rapid browsing rechecks only the settled visible members', (
    tester,
  ) async {
    await browseQuickly(tester);
    denied.add('room_11');
    await tester.pump(const Duration(milliseconds: 699));
    expect(active, isEmpty);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pumpAndSettle();
    expect(active, {'room_12', 'room_13'});
    expect(opened, isNot(contains('room_11')));
    expect(checks.skip(6), ['room_11', 'room_12', 'room_13']);
    expect(peak, 2);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a pending preview cannot outlive the signed-in rail', (
    tester,
  ) async {
    await browseQuickly(tester);
    await tester.pumpWidget(
      home(joined: [for (var i = 1; i <= 28; i++) room(i)], signedIn: false),
    );
    await tester.pump(const Duration(seconds: 1));
    expect(checks, hasLength(6));
    expect(active, isEmpty);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the delayed preview uses a reordered list and fresh access', (
    tester,
  ) async {
    await browseQuickly(tester);
    await tester.pumpWidget(
      home(joined: [for (var i = 28; i >= 1; i--) room(i)]),
    );
    denied.add('room_18');
    await tester.pump(const Duration(milliseconds: 710));
    await tester.pumpAndSettle();
    expect(checks.skip(6), ['room_18', 'room_17', 'room_16']);
    expect(active, {'room_17', 'room_16'});
    expect(peak, 2);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a delayed preview cannot re-open a background session', (
    tester,
  ) async {
    await browseQuickly(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    addTearDown(() {
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    });
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(checks, hasLength(6));
    expect(active, isEmpty);
    denied.add('room_12');
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pumpAndSettle();
    expect(active, {'room_11', 'room_13'});
    expect(checks.skip(6), ['room_11', 'room_12', 'room_13']);
    expect(peak, 2);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'settled members recover after a transient outage while scrolling',
    (tester) async {
      final position = await browseQuickly(tester);
      unawaited(
        position.animateTo(
          14 * 276,
          duration: const Duration(milliseconds: 1200),
          curve: Curves.linear,
        ),
      );
      for (var frame = 0; frame < 14; frame++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(checks, hasLength(6));
      offline.add('room_15');
      await tester.pump(const Duration(milliseconds: 720));
      await tester.pumpAndSettle();
      expect(active, {'room_16'});
      offline.clear();
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
      expect(active, {'room_15', 'room_16'});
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
