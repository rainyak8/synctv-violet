import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/core/presentation/widgets/app_form_controls.dart';
import 'package:synctv_app/features/home/showcase/home_showcase.dart';
import 'package:synctv_app/features/home/presentation/home_view.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/contracts/account_models.dart';
import 'package:synctv_app/src/generated/proto/client.pbenum.dart' as client;
import 'package:synctv_app/core/presentation/widgets/cinema_backdrop.dart';
import 'package:synctv_app/features/home/presentation/widgets/cinema_billboard.dart';
import 'package:synctv_app/features/home/presentation/widgets/cinema_room_card.dart';
import 'package:synctv_app/l10n/l10n.dart';
import 'package:synctv_app/theme/app_theme.dart';

import '../../test_app.dart';

void main() {
  Future<void> setViewport(WidgetTester tester, Size size) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = size;
    addTearDown(tester.view.reset);
  }

  testWidgets('rail buttons leave posters clear and advance whole rooms', (
    tester,
  ) async {
    await setViewport(tester, const Size(390, 844));
    await tester.pumpWidget(const HomeShowcaseApp());
    await tester.pumpAndSettle();
    final next = byAppTooltip('Next rooms').first;
    final previous = byAppTooltip('Previous rooms').first;
    final first = find.ancestor(
      of: find.text(homeShowcaseRooms[1].roomName).first,
      matching: find.byType(CinemaRoomCard),
    );
    final bounds = tester.getRect(first);
    expect(tester.getRect(next).bottom, lessThan(bounds.top));
    expect(tester.getRect(previous).bottom, lessThan(bounds.top));
    final icon = find.descendant(of: next, matching: find.byType(Icon)).first;
    Focus.of(tester.element(icon)).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    final second = find.ancestor(
      of: find.text(homeShowcaseRooms[2].roomName).first,
      matching: find.byType(CinemaRoomCard),
    );
    expect(tester.getRect(second).left, closeTo(bounds.left, 1));
    await tester.tap(previous);
    await tester.pumpAndSettle();
    expect(tester.getRect(first).left, closeTo(bounds.left, 1));
    expect(tester.takeException(), isNull);
  });

  testWidgets('a selected category is visible without scrolling the page', (
    tester,
  ) async {
    await setViewport(tester, const Size(390, 844));
    await tester.pumpWidget(
      HomeShowcaseApp(
        state: homeShowcaseState(selectedCategoryId: 'documentary'),
      ),
    );
    await tester.pumpAndSettle();
    final choice = find.widgetWithText(AppChip, 'Documentary');
    final bounds = tester.getRect(choice);
    expect(bounds.left, greaterThanOrEqualTo(15));
    expect(bounds.right, lessThanOrEqualTo(375));
    expect(find.byType(TextField).hitTestable(), findsOneWidget);
    final page = tester
        .state<ScrollableState>(
          find
              .byWidgetPredicate(
                (widget) =>
                    widget is Scrollable &&
                    widget.axisDirection == AxisDirection.down,
              )
              .first,
        )
        .position;
    expect(page.pixels, 0);
  });

  testWidgets('no results offers a direct way to clear the current query', (
    tester,
  ) async {
    await setViewport(tester, const Size(390, 844));
    final searches = <String>[];
    final callbacks = homeShowcaseCallbacks(onSearch: searches.add);
    await tester.pumpWidget(HomeShowcaseApp(callbacks: callbacks));
    await tester.enterText(find.byType(TextField), 'not found');
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pumpWidget(
      HomeShowcaseApp(
        state: homeShowcaseState(rooms: [], featuredRooms: [], joinedRooms: []),
        callbacks: callbacks,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('No rooms match the current filters'), findsOneWidget);
    await tester.tap(find.widgetWithText(AppActionButton, 'Clear'));
    await tester.pumpAndSettle();
    expect(searches, ['not found', '']);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      isEmpty,
    );
  });

  for (final scale in [1.0, 3.0]) {
    testWidgets('long category fits a phone viewport at $scale', (
      tester,
    ) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(320, 568);
      addTearDown(tester.view.reset);
      const name = 'International cinema and documentary discussion screenings';
      String? selected;
      await tester.pumpWidget(
        HomeShowcaseApp(
          callbacks: homeShowcaseCallbacks(
            onSelectCategory: (id) => selected = id,
          ),
          textScaler: TextScaler.linear(scale),
          state: homeShowcaseState(
            categories: const [
              RoomCategoryInfo(
                id: 'long',
                key: 'long',
                name: name,
                description: '',
                sortOrder: 0,
                isEnabled: true,
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      final chip = find.widgetWithText(AppChip, name);
      await tester.scrollUntilVisible(
        find.widgetWithText(AppChip, 'All categories'),
        250,
        scrollable: find
            .byWidgetPredicate(
              (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
            )
            .first,
      );
      await tester.scrollUntilVisible(
        chip,
        200,
        scrollable: find.ancestor(
          of: find.widgetWithText(AppChip, 'All categories'),
          matching: find.byWidgetPredicate(
            (w) => w is Scrollable && w.axisDirection == AxisDirection.right,
          ),
        ),
      );
      expect(tester.getSize(chip).width, lessThanOrEqualTo(292));
      expect(byAppTooltip(name), findsOneWidget);
      await tester.ensureVisible(chip);
      await tester.pumpAndSettle();
      final gesture = await tester.startGesture(tester.getCenter(chip));
      await tester.pump(const Duration(seconds: 1));
      await tester.pumpAndSettle();
      expect(find.text(name), findsNWidgets(2));
      await gesture.up();
      await tester.pump(const Duration(seconds: 3));
      await tester.tap(chip);
      expect(selected, 'long');
      expect(tester.takeException(), isNull);
    });
  }

  HomeViewState signedOut({SyncTvRoom? room}) => HomeViewState(
    identity: const AnonymousSessionIdentity(),
    hasServer: true,
    isLoading: false,
    isLoadingTaxonomy: false,
    rooms: [?room],
    featuredRooms: const [],
    joinedRooms: const [],
    categories: const [],
    totalRooms: room == null ? 0 : 1,
    page: 1,
    pageCount: 1,
    selectedCategoryId: '',
    selectedLabelCount: 0,
    favoriteRoomIdsInFlight: const {},
  );

  testWidgets(
    'signed-out home has an actionable text welcome across viewports',
    (tester) async {
      var logins = 0;
      for (final size in const [
        Size(1280, 800),
        Size(390, 844),
        Size(844, 390),
        Size(568, 320),
      ]) {
        await setViewport(tester, size);
        await tester.pumpWidget(
          HomeShowcaseApp(
            state: signedOut(),
            callbacks: homeShowcaseCallbacks(onOpenLogin: () => logins++),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.byType(CinemaBackdrop), findsOneWidget);
        expect(tester.getSize(find.byType(CinemaBackdrop)).width, size.width);
        expect(find.text('Watch together'), findsOneWidget);
        expect(find.text('No rooms match the current filters'), findsNothing);
        expect(find.byType(TextField), findsOneWidget);
        expect(
          tester.getBottomLeft(find.byType(AppOverlayActionButton)).dy,
          lessThanOrEqualTo(size.height),
        );
        await tester.tap(find.text('Sign in to join'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
      expect(logins, 4);
    },
  );

  final guestRoom = homeShowcaseRooms.first.copyWith(
    roomName: '周末电影',
    creator: 'Iris',
    description: '',
    joined: false,
    isFavorite: false,
    onlineMemberCount: 0,
    onlineGuestCount: 0,
    discoveryAccess: client.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_SIGN_IN,
  );
  for (final size in const [
    Size(844, 390),
    Size(740, 360),
    Size(667, 375),
    Size(568, 320),
    Size(1280, 360),
  ]) {
    testWidgets(
      'the complete guest room action fits before scrolling at $size',
      (tester) async {
        await setViewport(tester, size);
        final opened = <SyncTvRoom>[];
        await tester.pumpWidget(
          HomeShowcaseApp(
            state: signedOut(room: guestRoom),
            callbacks: homeShowcaseCallbacks(onOpenRoom: opened.add),
          ),
        );
        await tester.pumpAndSettle();
        final action = find.byType(AppOverlayActionButton);
        final title = tester.getRect(find.text(guestRoom.roomName));
        final creator = tester.getRect(find.text(guestRoom.creator));
        final button = tester.getRect(action);
        expect(title.height, lessThanOrEqualTo(50));
        expect(title.bottom, lessThanOrEqualTo(creator.top));
        expect(creator.bottom, lessThanOrEqualTo(button.top));
        expect(button.bottom, lessThanOrEqualTo(size.height - 12));
        expect(button.height, greaterThanOrEqualTo(44));
        expect(action.hitTestable(), findsOneWidget);
        await tester.tap(find.text('Sign in to join'));
        expect(opened, [guestRoom]);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'landscape controls clear gesture insets and large text can scroll',
    (tester) async {
      await setViewport(tester, const Size(844, 390));
      tester.view.padding = const FakeViewPadding(
        left: 47,
        right: 47,
        bottom: 21,
      );
      final room = guestRoom.copyWith(
        roomName: '周末电影放映室 · 一起看电影',
        description:
            'This description is longer than a single line on a phone.',
      );
      final opened = <SyncTvRoom>[];
      Widget home(double scale) => HomeShowcaseApp(
        state: signedOut(room: room),
        callbacks: homeShowcaseCallbacks(onOpenRoom: opened.add),
        textScaler: TextScaler.linear(scale),
      );
      await tester.pumpWidget(home(1));
      await tester.pumpAndSettle();
      final action = find.byType(AppOverlayActionButton);
      final bounds = tester.getRect(action);
      expect(bounds.left, greaterThanOrEqualTo(47));
      expect(bounds.bottom, lessThanOrEqualTo(390 - 21));
      await tester.pumpWidget(home(2));
      await tester.pumpAndSettle();
      await tester.ensureVisible(action);
      await tester.pumpAndSettle();
      expect(action.hitTestable(), findsOneWidget);
      await tester.tap(action);
      expect(opened, [room]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('filtering removes the billboard and keeps one search field', (
    tester,
  ) async {
    for (final size in const [Size(1180, 850), Size(390, 844)]) {
      await setViewport(tester, size);
      await tester.pumpWidget(const HomeShowcaseApp());
      await tester.pumpAndSettle();
      expect(find.byType(CinemaBillboard), findsOneWidget);
      expect(find.text(homeShowcaseRooms.first.roomName), findsOneWidget);
      expect(find.text(homeShowcaseRooms[1].roomName), findsOneWidget);
      final field = find.byType(EditableText);
      expect(field.hitTestable(), findsOneWidget);
      await tester.tap(field);
      await tester.pumpAndSettle();
      await tester.pumpWidget(
        HomeShowcaseApp(
          state: homeShowcaseState(
            rooms: const [],
            selectedCategoryId: 'animation',
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(CinemaBillboard), findsNothing);
      expect(find.text('No rooms match the current filters'), findsOneWidget);
      expect(tester.widget<EditableText>(field).focusNode.hasFocus, isTrue);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('a single room has one entry and independent favorite action', (
    tester,
  ) async {
    await setViewport(tester, const Size(1440, 900));
    final room = homeShowcaseRooms.first;
    final opened = <SyncTvRoom>[];
    final saved = <SyncTvRoom>[];
    await tester.pumpWidget(
      HomeShowcaseApp(
        state: homeShowcaseState(
          rooms: [room],
          featuredRooms: [room],
          joinedRooms: [room],
        ),
        callbacks: homeShowcaseCallbacks(
          onOpenRoom: opened.add,
          onToggleFavorite: saved.add,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final card = find.byType(CinemaRoomCard);
    expect(card, findsOneWidget);
    expect(tester.getSize(card).width, greaterThan(1200));
    await tester.tap(byAppTooltip('Remove from favorites'));
    expect(saved, [room]);
    expect(opened, isEmpty);
    await tester.tap(find.text('Continue watching'));
    expect(opened, [room]);
    await tester.tap(card);
    expect(opened, [room, room]);
  });

  testWidgets(
    'short featured rows span a laptop and keep both titles in view',
    (tester) async {
      await setViewport(tester, const Size(1366, 860));
      for (final count in [2, 3]) {
        final rooms = homeShowcaseRooms.take(count + 1).toList();
        await tester.pumpWidget(
          HomeShowcaseApp(
            state: homeShowcaseState(
              rooms: rooms,
              featuredRooms: rooms,
              joinedRooms: [],
            ),
          ),
        );
        await tester.pumpAndSettle();
        final cards = find.byWidgetPredicate(
          (widget) => widget is CinemaRoomCard && !widget.spotlight,
        );
        expect(cards, findsNWidgets(count));
        final first = tester.getRect(cards.first);
        final last = tester.getRect(cards.last);
        expect(first.width, closeTo(last.width, 1));
        expect(last.right, closeTo(1366 - first.left, 1));
        expect(last.top, first.top);
        expect(find.text(rooms.last.roomName).hitTestable(), findsOneWidget);
      }
    },
  );

  testWidgets('two occupied rooms share the stage, idle rooms stay reachable', (
    tester,
  ) async {
    final rooms = homeShowcaseRooms.take(2).toList();
    final idle = homeShowcaseRooms[2].copyWith(
      onlineMemberCount: 0,
      onlineGuestCount: 0,
    );
    SyncTvRoom? opened;
    for (final width in [1440.0, 390.0]) {
      await setViewport(tester, Size(width, 900));
      await tester.pumpWidget(
        HomeShowcaseApp(
          state: homeShowcaseState(
            rooms: [idle, ...rooms],
            featuredRooms: rooms,
            joinedRooms: rooms,
          ),
          callbacks: homeShowcaseCallbacks(onOpenRoom: (room) => opened = room),
        ),
      );
      await tester.pumpAndSettle();
      final cards = find.byType(CinemaRoomCard);
      final first = tester.getRect(cards.at(0));
      final second = tester.getRect(cards.at(1));
      if (width > 1000) {
        expect(second.left, greaterThan(first.right));
      } else {
        expect(second.top, greaterThan(first.bottom));
      }
      expect(find.text(rooms.first.roomName), findsOneWidget);
      expect(find.text(rooms.last.roomName), findsOneWidget);
      // On phones both hero cards can fill the sliver's entire cache extent.
      final idleRoom = find.text(idle.roomName);
      await tester.scrollUntilVisible(
        idleRoom,
        250,
        scrollable: find
            .byWidgetPredicate(
              (w) => w is Scrollable && w.axisDirection == AxisDirection.down,
            )
            .first,
      );
      await tester.pumpAndSettle();
      expect(idleRoom.hitTestable(), findsOneWidget);
      await tester.tap(idleRoom);
      expect(opened, same(idle));
      opened = null;
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('a blocked room keeps its own access state across sections', (
    tester,
  ) async {
    await setViewport(tester, const Size(1440, 900));
    final room = homeShowcaseRooms.first;
    final banned = room.copyWith(isBanned: true);
    await tester.pumpWidget(
      HomeShowcaseApp(
        state: homeShowcaseState(
          rooms: [banned],
          featuredRooms: const [],
          joinedRooms: [room],
        ),
      ),
    );
    await tester.pumpAndSettle();
    final cards = tester.widgetList<CinemaRoomCard>(
      find.byType(CinemaRoomCard),
    );
    expect(cards.singleWhere((card) => card.isBanned).onTap, isNull);
    expect(cards.singleWhere((card) => !card.isBanned).onTap, isNotNull);
  });

  testWidgets('Chinese titles keep both edges inside a paired billboard', (
    tester,
  ) async {
    await setViewport(tester, const Size(1344, 768));
    final pair = [
      homeShowcaseRooms.first.copyWith(roomName: '百人影厅'),
      homeShowcaseRooms[1].copyWith(roomName: '周末电影院'),
    ];
    await tester.pumpWidget(
      HomeShowcaseApp(
        state: homeShowcaseState(
          rooms: pair,
          featuredRooms: pair,
          joinedRooms: pair,
        ),
      ),
    );
    await tester.pumpAndSettle();
    for (final room in pair) {
      final title = find.text(room.roomName);
      final card = tester.getRect(
        find.ancestor(of: title, matching: find.byType(CinemaRoomCard)),
      );
      final bounds = tester.getRect(title);
      expect(bounds.left - card.left, greaterThanOrEqualTo(24));
      expect(card.right - bounds.right, greaterThanOrEqualTo(24));
      expect(bounds.width, greaterThan(100));
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('poster content grows for large text on a narrow phone', (
    tester,
  ) async {
    await setViewport(tester, const Size(320, 568));
    final rooms = homeShowcaseRooms.take(2).toList();
    await tester.pumpWidget(
      HomeShowcaseApp(
        textScaler: const TextScaler.linear(3),
        state: homeShowcaseState(
          rooms: rooms,
          featuredRooms: const [],
          joinedRooms: const [],
          categories: const [],
        ),
      ),
    );
    await tester.pumpAndSettle();
    final bookmark = byAppTooltip('Add room to favorites');
    await tester.ensureVisible(bookmark);
    await tester.pumpAndSettle();
    expect(bookmark.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'home view renders without layout errors at product breakpoints',
    (tester) async {
      for (final size in const [
        Size(320, 568),
        Size(390, 844),
        Size(834, 1194),
        Size(1440, 1000),
      ]) {
        await setViewport(tester, size);
        for (final scale in [1.0, 2.0, 3.0]) {
          tester.platformDispatcher.textScaleFactorTestValue = scale;
          addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
          await tester.pumpWidget(const HomeShowcaseApp());
          await tester.pumpAndSettle();

          expect(find.text('Featured rooms'), findsOneWidget);
          expect(find.text('Popular rooms'), findsOneWidget);
          expect(find.byType(CinemaRoomCard), findsWidgets);
          expect(
            tester.takeException(),
            isNull,
            reason: 'viewport: $size, scale: $scale',
          );
        }
      }
    },
  );

  testWidgets('room results are built lazily and use one column on phones', (
    tester,
  ) async {
    await setViewport(tester, const Size(390, 844));
    final rooms = List.generate(
      120,
      (index) => homeShowcaseRooms.first.copyWith(
        roomId: 'room-$index',
        roomName: 'Room $index',
      ),
    );
    await tester.pumpWidget(
      HomeShowcaseApp(
        state: homeShowcaseState(
          rooms: rooms,
          featuredRooms: const [],
          joinedRooms: const [],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(CinemaRoomCard).evaluate().length, lessThan(10));
    expect(
      tester.getSize(find.byType(CinemaRoomCard).first).width,
      greaterThan(300),
    );
    await tester.drag(find.byType(CustomScrollView), const Offset(0, -650));
    await tester.pumpAndSettle();
    expect(find.text('Room 3'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('failed discovery shows retry instead of an empty room state', (
    tester,
  ) async {
    await setViewport(tester, const Size(390, 844));
    await tester.pumpWidget(
      HomeShowcaseApp(
        state: homeShowcaseState(
          rooms: const [],
          featuredRooms: const [],
          joinedRooms: const [],
          loadError: 'GET /api/rooms/discover: HTTP 503',
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Couldn’t load rooms'), findsOneWidget);
    expect(
      find.text('Check your connection or choose another server.'),
      findsOneWidget,
    );
    expect(find.textContaining('/api/rooms/'), findsNothing);
    expect(byAppTooltip('Retry'), findsOneWidget);
    expect(find.text('No rooms'), findsNothing);
  });

  testWidgets(
    'failed refresh keeps rooms without exposing the server response',
    (tester) async {
      await setViewport(tester, const Size(390, 844));
      await tester.pumpWidget(
        HomeShowcaseApp(
          state: homeShowcaseState(
            loadError: 'GET /api/rooms/discover: HTTP 504',
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(CinemaRoomCard), findsWidgets);
      expect(
        find.text('Couldn’t refresh. Showing the last available rooms.'),
        findsOneWidget,
      );
      expect(find.textContaining('/api/rooms/'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('escape clears one search without interrupting composition', (
    tester,
  ) async {
    final searches = <String>[];
    await tester.pumpWidget(
      HomeShowcaseApp(callbacks: homeShowcaseCallbacks(onSearch: searches.add)),
    );
    final field = find.byType(TextField).first;
    await tester.enterText(field, 'film');
    final editor = tester.widget<EditableText>(find.byType(EditableText).first);
    editor.controller.value = editor.controller.value.copyWith(
      composing: const TextRange(start: 0, end: 4),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(editor.controller.text, 'film');
    expect(searches, isEmpty);
    editor.controller.clearComposing();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 400));
    expect(editor.controller.text, isEmpty);
    expect(searches, ['']);
    expect(editor.focusNode.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(editor.focusNode.hasFocus, isFalse);
    expect(searches, ['']);
  });

  void editQuery(WidgetTester tester, String text, {bool composing = false}) {
    tester.testTextInput.updateEditingValue(
      TextEditingValue(
        text: text,
        selection: TextSelection.collapsed(offset: text.length),
        composing: composing
            ? TextRange(start: 0, end: text.length)
            : TextRange.empty,
      ),
    );
  }

  testWidgets('search waits for an unchanged IME commit and submits once', (
    tester,
  ) async {
    final queries = <String>[];
    await tester.pumpWidget(
      HomeShowcaseApp(callbacks: homeShowcaseCallbacks(onSearch: queries.add)),
    );
    await tester.showKeyboard(find.byType(TextField));
    editQuery(tester, '影片', composing: true);
    await tester.pump(const Duration(milliseconds: 700));
    expect(queries, isEmpty);
    editQuery(tester, '影片');
    await tester.pump(const Duration(milliseconds: 349));
    expect(queries, isEmpty);
    await tester.pump(const Duration(milliseconds: 1));
    expect(queries, ['影片']);
    editQuery(tester, 'violet', composing: true);
    await tester.pump(const Duration(milliseconds: 500));
    editQuery(tester, 'violet');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump(const Duration(seconds: 1));
    expect(queries, ['影片', 'violet']);
  });

  testWidgets(
    'search cancels stale composition on edits and identity changes',
    (tester) async {
      final queries = <String>[];
      final callbacks = homeShowcaseCallbacks(onSearch: queries.add);
      await tester.pumpWidget(HomeShowcaseApp(callbacks: callbacks));
      final field = find.byType(TextField);
      await tester.showKeyboard(field);
      final controller = tester.widget<TextField>(field).controller!;
      editQuery(tester, 'pian', composing: true);
      await tester.pump(const Duration(milliseconds: 600));
      editQuery(tester, '片');
      await tester.pump(const Duration(milliseconds: 500));
      expect(queries, ['片']);
      editQuery(tester, 'draft', composing: true);
      await tester.pump(const Duration(milliseconds: 500));
      controller.text = 'restored';
      await tester.pump(const Duration(milliseconds: 500));
      expect(queries, ['片']);
      editQuery(tester, 'private', composing: true);
      await tester.pump(const Duration(milliseconds: 650));
      await tester.pumpWidget(
        HomeShowcaseApp(state: signedOut(), callbacks: callbacks),
      );
      expect(tester.widget<TextField>(field).controller, same(controller));
      controller.clearComposing();
      await tester.pump(const Duration(seconds: 1));
      expect(queries, ['片']);
      await tester.showKeyboard(field);
      editQuery(tester, 'next');
      await tester.pump(const Duration(milliseconds: 400));
      expect(queries, ['片', 'next']);
      editQuery(tester, 'stale');
      await tester.pump(const Duration(milliseconds: 200));
      await tester.pumpWidget(HomeShowcaseApp(callbacks: callbacks));
      await tester.pump(const Duration(milliseconds: 500));
      expect(queries, ['片', 'next']);
    },
  );

  testWidgets('search pauses when the IME resumes an existing edit', (
    tester,
  ) async {
    final queries = <String>[];
    await tester.pumpWidget(
      HomeShowcaseApp(callbacks: homeShowcaseCallbacks(onSearch: queries.add)),
    );
    final field = find.byType(TextField);
    await tester.showKeyboard(field);
    editQuery(tester, 'film');
    await tester.pump(const Duration(milliseconds: 250));
    editQuery(tester, 'film', composing: true);
    await tester.pump(const Duration(milliseconds: 600));
    expect(queries, isEmpty);
    editQuery(tester, 'film');
    await tester.pump(const Duration(milliseconds: 200));
    tester.widget<TextField>(field).controller!.selection =
        const TextSelection.collapsed(offset: 2);
    await tester.pump(const Duration(milliseconds: 150));
    expect(queries, ['film']);
    await tester.pump(const Duration(milliseconds: 600));
    expect(queries, ['film']);
  });

  testWidgets('search debounces typing and submit cancels a pending request', (
    tester,
  ) async {
    final queries = <String>[];
    await tester.pumpWidget(
      HomeShowcaseApp(callbacks: homeShowcaseCallbacks(onSearch: queries.add)),
    );
    final field = find.byType(TextField).first;
    await tester.enterText(field, 'f');
    await tester.pump(const Duration(milliseconds: 200));
    await tester.enterText(field, 'film');
    await tester.pump(const Duration(milliseconds: 350));
    expect(queries, ['film']);
    await tester.enterText(field, 'cinema');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pump(const Duration(milliseconds: 400));
    expect(queries, ['film', 'cinema']);
    await tester.enterText(field, '');
    expect(queries.last, '');
  });

  testWidgets(
    'room, favorite, search, and category commands reach controller',
    (tester) async {
      await setViewport(tester, const Size(1440, 1000));
      SyncTvRoom? openedRoom;
      SyncTvRoom? favoriteRoom;
      String? search;
      String? category;
      await tester.pumpWidget(
        HomeShowcaseApp(
          callbacks: homeShowcaseCallbacks(
            onOpenRoom: (room) => openedRoom = room,
            onToggleFavorite: (room) => favoriteRoom = room,
            onSearch: (value) => search = value,
            onSelectCategory: (value) => category = value,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.byType(CinemaRoomCard).first);
      await tester.pumpAndSettle();
      expect(openedRoom?.roomId, 'friday-cinema');

      await tester.tap(byAppTooltip('Remove from favorites').first);
      await tester.pumpAndSettle();
      expect(favoriteRoom?.roomId, 'friday-cinema');

      final searchField = find.byType(TextField).first;
      await tester.enterText(searchField, 'documentary');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      expect(search, 'documentary');

      await tester.tap(find.text('Animation').first);
      await tester.pumpAndSettle();
      expect(category, 'animation');
    },
  );

  testWidgets('featured-only discovery omits an empty popular section', (
    tester,
  ) async {
    await setViewport(tester, const Size(1440, 1000));
    await tester.pumpWidget(
      HomeShowcaseApp(state: homeShowcaseState(rooms: const [])),
    );
    await tester.pumpAndSettle();

    expect(find.text('Featured rooms'), findsOneWidget);
    expect(find.text('Popular rooms'), findsNothing);
    expect(find.text('No rooms match the current filters'), findsNothing);
  });

  testWidgets('loading keeps discovery controls and server switching usable', (
    tester,
  ) async {
    await setViewport(tester, const Size(390, 844));
    var openServerCalls = 0;
    await tester.pumpWidget(
      HomeShowcaseApp(
        state: homeShowcaseState(
          rooms: const [],
          featuredRooms: const [],
          isLoading: true,
        ),
        callbacks: homeShowcaseCallbacks(
          onOpenServerSettings: () => openServerCalls++,
        ),
      ),
    );
    await tester.pump();

    expect(find.byType(AppLinearProgress), findsOneWidget);
    expect(find.byType(TextField), findsOneWidget);
    final serverButton = find.widgetWithText(AppActionButton, 'Server');
    expect(serverButton, findsOneWidget);

    await tester.ensureVisible(serverButton);
    await tester.pump();
    await tester.tap(serverButton);
    expect(openServerCalls, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('room created by the current user has an ownership badge', (
    tester,
  ) async {
    await setViewport(tester, const Size(1440, 1000));
    final ownedRoom = homeShowcaseRooms.first.copyWith(
      roomId: 'owned-room',
      creatorId: 'showcase-user',
      joined: true,
    );
    await tester.pumpWidget(
      HomeShowcaseApp(state: homeShowcaseState(rooms: [ownedRoom])),
    );
    await tester.pumpAndSettle();

    expect(find.text('Created by me'), findsOneWidget);
  });

  for (final size in const [
    Size(320, 568),
    Size(390, 844),
    Size(568, 320),
    Size(844, 390),
    Size(768, 1024),
    Size(1366, 768),
  ]) {
    testWidgets('search stays in place as the room feed changes at $size', (
      tester,
    ) async {
      await setViewport(tester, size);
      final search = find.byType(AppSearchField);
      final editor = find.byType(EditableText);
      final loading = homeShowcaseState(
        rooms: const [],
        featuredRooms: const [],
        joinedRooms: const [],
        categories: const [],
        isLoading: true,
      );
      HomeViewState empty({String? error}) => homeShowcaseState(
        rooms: const [],
        featuredRooms: const [],
        joinedRooms: const [],
        loadError: error,
      );
      await tester.pumpWidget(HomeShowcaseApp(state: loading));
      final initial = tester.getRect(search);
      final focus = tester.widget<EditableText>(editor).focusNode;
      expect(search.hitTestable(), findsOneWidget);
      for (final state in [
        homeShowcaseState(),
        homeShowcaseState(isLoading: true),
        empty(error: 'failed'),
        loading,
        empty(),
        homeShowcaseState(
          rooms: homeShowcaseRooms.take(2).toList(),
          featuredRooms: const [],
        ),
      ]) {
        await tester.pumpWidget(HomeShowcaseApp(state: state));
        await tester.pump(const Duration(milliseconds: 400));
        expect(tester.getRect(search).top, closeTo(initial.top, 8));
        expect(search.hitTestable(), findsOneWidget);
        expect(tester.widget<EditableText>(editor).focusNode, same(focus));
        expect(tester.takeException(), isNull);
      }
    });
  }

  testWidgets('rotation preserves the focused query and one pending search', (
    tester,
  ) async {
    await setViewport(tester, const Size(390, 844));
    final searches = <String>[];
    await tester.pumpWidget(
      HomeShowcaseApp(callbacks: homeShowcaseCallbacks(onSearch: searches.add)),
    );
    final field = find.byType(EditableText);
    await tester.enterText(field, 'cinema');
    await tester.pump(const Duration(milliseconds: 100));
    final editor = tester.widget<EditableText>(field);
    tester.view.physicalSize = const Size(844, 390);
    await tester.pump();
    expect(
      tester.widget<EditableText>(field).focusNode,
      same(editor.focusNode),
    );
    expect(editor.focusNode.hasFocus, isTrue);
    await tester.pump(const Duration(milliseconds: 250));
    expect(searches, ['cinema']);
    tester.view.physicalSize = const Size(390, 844);
    await tester.pumpAndSettle();
    expect(editor.focusNode.hasFocus, isTrue);
    expect(editor.controller.text, 'cinema');
    expect(searches, ['cinema']);
    expect(tester.takeException(), isNull);
  });

  testWidgets('create room keeps readable colors in both navigation themes', (
    tester,
  ) async {
    await setViewport(tester, const Size(1366, 768));
    final search = TextEditingController();
    addTearDown(search.dispose);
    for (final theme in [AppTheme.dark, AppTheme.light]) {
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          theme: theme,
          home: HomeView(
            state: homeShowcaseState(),
            callbacks: homeShowcaseCallbacks(),
            searchController: search,
          ),
        ),
      );
      await tester.pumpAndSettle();
      final label = find.descendant(
        of: find.byType(AppPageBar),
        matching: find.text('Create room'),
      );
      final element = tester.element(label);
      final ink = DefaultTextStyle.of(element).style.color!;
      final fill = element.findAncestorWidgetOfExactType<Material>()?.color;
      final background = Color.alphaBlend(
        fill ?? Colors.transparent,
        theme.scaffoldBackgroundColor,
      );
      final a = Color.alphaBlend(ink, background).computeLuminance() + .05;
      final b = background.computeLuminance() + .05;
      expect(a > b ? a / b : b / a, greaterThanOrEqualTo(4.5));
    }
  });

  testWidgets('cutout landscape keeps room filters and the query usable', (
    tester,
  ) async {
    await setViewport(tester, const Size(480, 320));
    tester.view.padding = const FakeViewPadding(
      left: 47,
      right: 47,
      bottom: 21,
    );
    await tester.pumpWidget(
      HomeShowcaseApp(state: homeShowcaseState(selectedCategoryId: 'movies')),
    );
    await tester.enterText(find.byType(EditableText), 'news');
    await tester.pumpAndSettle();
    expect(tester.getSize(find.byType(EditableText)).width, greaterThan(22));
    await tester.tap(byAppTooltip('More actions'));
    await tester.pumpAndSettle();
    for (final action in [
      'Labels',
      'Clear category and label filters',
      'Refresh',
    ]) {
      expect(
        find.widgetWithText(MenuItemButton, action).hitTestable(),
        findsOneWidget,
      );
    }
    await tester.tap(find.widgetWithText(MenuItemButton, 'Refresh'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<EditableText>(find.byType(EditableText)).controller.text,
      'news',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('a late first room keeps the focused search above the keyboard', (
    tester,
  ) async {
    await setViewport(tester, const Size(390, 740));
    final field = find.byType(EditableText);
    await tester.pumpWidget(
      HomeShowcaseApp(
        state: homeShowcaseState(
          rooms: const [],
          featuredRooms: const [],
          joinedRooms: const [],
          isLoading: true,
        ),
      ),
    );
    await tester.tap(field);
    await tester.pump();
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await tester.pump(const Duration(seconds: 12));
    final editor = tester.widget<EditableText>(field);
    expect(editor.focusNode.hasFocus, isTrue);
    final room = homeShowcaseRooms.first;
    await tester.pumpWidget(
      HomeShowcaseApp(
        state: homeShowcaseState(
          rooms: [room],
          featuredRooms: [room],
          joinedRooms: const [],
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester.widget<EditableText>(field).focusNode,
      same(editor.focusNode),
    );
    expect(editor.focusNode.hasFocus, isTrue);
    expect(tester.getRect(field).bottom, lessThanOrEqualTo(420));
    expect(field.hitTestable(), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('home search keeps the keyboard through a list drag', (
    tester,
  ) async {
    // Regression (Android IME auto-close): the discovery search field lives
    // inside the home CustomScrollView, so that scrollable must not dismiss
    // the keyboard on drag. With the keyboard open the viewport shrinks, the
    // list becomes scrollable, and the IME-entrance layout shift under a
    // still-touching finger reads as a drag, closing the keyboard right
    // after it opened.
    await setViewport(tester, const Size(390, 844));
    await tester.pumpWidget(const HomeShowcaseApp());
    await tester.pumpAndSettle();

    final field = find.byType(EditableText).first;
    await tester.tap(field);
    await tester.pumpAndSettle();
    expect(
      tester.widget<EditableText>(field).focusNode.hasFocus,
      isTrue,
      reason: 'tapping the discovery search field must focus it',
    );

    // The keyboard opens; the shrunken viewport makes the list scrollable.
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await tester.pump();
    await tester.pumpAndSettle();

    // A small drag inside the list must scroll it without dropping focus
    // from the search field.
    await tester.drag(field, const Offset(0, -24));
    await tester.pumpAndSettle();

    expect(
      tester.widget<EditableText>(field).focusNode.hasFocus,
      isTrue,
      reason:
          'dragging the discovery list must keep the focused search field '
          'and the keyboard open (the onDrag behavior closed the IME '
          'immediately after it opened on Android)',
    );
  });

  testWidgets('account menu icons remain visible in the light theme', (
    tester,
  ) async {
    await setViewport(tester, const Size(1440, 1000));
    await tester.pumpWidget(const HomeShowcaseApp());
    await tester.pumpAndSettle();

    await tester.tap(find.byTooltip('Account menu'));
    await tester.pumpAndSettle();

    final accountIcon = tester.widget<Icon>(
      find.byIcon(Icons.account_circle_rounded),
    );
    expect(
      accountIcon.color,
      Theme.of(tester.element(find.byType(HomeView))).colorScheme.onSurface,
    );
    expect(find.text('Account center'), findsOneWidget);
  });
}
