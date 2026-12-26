import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/features/room/presentation/room_shell_view.dart';
import 'package:synctv_app/features/room/presentation/widgets/playlist_empty_state.dart';
import 'package:synctv_app/l10n/l10n.dart';
import 'package:synctv_app/core/presentation/widgets/app_form_controls.dart';
import 'package:synctv_app/theme/app_theme.dart';

import '../../test_app.dart';

Widget _app({
  required RoomShellState state,
  required RoomShellCallbacks callbacks,
  ThemeData? theme,
  Widget? secondary,
}) => MaterialApp(
  theme: theme,
  builder: buildThemedTestApp,
  locale: const Locale('en'),
  supportedLocales: AppLocalizations.supportedLocales,
  localizationsDelegates: AppLocalizations.localizationsDelegates,
  home: RoomShellView(
    state: state,
    callbacks: callbacks,
    latencyBadge: (compact) => AppBadge(
      label: Text(
        compact ? '24 ms' : 'Server 24 ms',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
      icon: Icons.network_check_rounded,
    ),
    primary: const ColoredBox(key: Key('video_surface'), color: Colors.black),
    secondary:
        secondary ??
        const ColoredBox(key: Key('collaboration_panel'), color: Colors.white),
  ),
);

void main() {
  Future<void> setViewport(WidgetTester tester, Size size) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = size;
    addTearDown(tester.view.reset);
  }

  Widget interactiveRoom({double keyboard = 0}) => _app(
    theme: AppTheme.dark,
    state: const RoomShellState(
      roomName: 'Friday Cinema Club',
      hasCurrentPlayback: true,
      compactChat: true,
      canControlPlayback: true,
      hasCurrentUser: true,
      canManageRoom: true,
    ),
    callbacks: RoomShellCallbacks(
      back: () {},
      stopPlayback: () {},
      openRoomSettings: () {},
    ),
    secondary: Column(
      key: const Key('collaboration_panel'),
      children: [
        const SizedBox(height: 188), // Presence, tabs and voice chat.
        const Spacer(),
        Padding(
          padding: EdgeInsets.only(bottom: keyboard + 8),
          child: const TextField(),
        ),
      ],
    ),
  );

  testWidgets(
    'resizing a room keeps the video mounted and the active chat draft',
    (tester) async {
      await setViewport(tester, const Size(1280, 720));
      await tester.pumpWidget(interactiveRoom());
      await tester.pumpAndSettle();
      final player = find.byKey(const Key('video_surface'));
      final original = tester.element(player);
      final editor = find.byType(EditableText);
      await tester.enterText(editor, 'See you at eight');
      for (final size in const [Size(834, 1194), Size(1024, 768)]) {
        await setViewport(tester, size);
        await tester.pumpAndSettle();
        expect(tester.element(player), same(original));
        expect(tester.widget<EditableText>(editor).focusNode.hasFocus, isTrue);
        expect(find.text('See you at eight'), findsOneWidget);
      }
    },
  );

  testWidgets(
    'hiding collaboration keeps the draft, removes focus and gives the video more space',
    (tester) async {
      await setViewport(tester, const Size(1280, 720));
      await tester.pumpWidget(interactiveRoom());
      await tester.pumpAndSettle();
      final player = find.byKey(const Key('video_surface'));
      final original = tester.element(player);
      final width = tester.getSize(player).width;
      final editor = find.byType(EditableText);
      final focus = tester.widget<EditableText>(editor).focusNode;
      await tester.enterText(editor, 'Friday at eight');
      await tester.tap(byAppTooltip('Room collaboration · Collapse'));
      await tester.pumpAndSettle();
      expect(tester.getSize(player).width, greaterThan(width + 320));
      expect(editor, findsNothing);
      expect(focus.hasFocus, isFalse);
      expect(tester.element(player), same(original));

      await setViewport(tester, const Size(390, 844));
      await tester.pumpAndSettle();
      expect(byAppTooltip('Room collaboration · Expand'), findsNothing);
      expect(find.text('Friday at eight'), findsOneWidget);

      await setViewport(tester, const Size(1280, 720));
      await tester.pumpAndSettle();
      await tester.tap(byAppTooltip('Room collaboration · Expand'));
      await tester.pumpAndSettle();
      expect(tester.getSize(player).width, width);
      expect(tester.element(player), same(original));
      expect(find.text('Friday at eight'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'the sidebar can be collapsed and restored using just the keyboard',
    (tester) async {
      await setViewport(tester, const Size(1280, 720));
      await tester.pumpWidget(interactiveRoom());
      await tester.pumpAndSettle();
      final toggle = find.byIcon(Icons.view_sidebar_rounded);
      Focus.of(tester.element(toggle)).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(EditableText), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(EditableText).hitTestable(), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.byType(EditableText), findsNothing);
      // Escape dismisses the focused button's tooltip before the room.
      await tester.pump(const Duration(seconds: 1));
      expect(find.text('Room collaboration · Expand'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Room collaboration · Expand'), findsNothing);
      expect(find.byType(EditableText), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.byType(EditableText).hitTestable(), findsOneWidget);
    },
  );

  testWidgets(
    'a small phone keeps the active chat editor reachable without scrolling',
    (tester) async {
      await setViewport(tester, const Size(320, 568));
      await tester.pumpWidget(interactiveRoom());
      await tester.pumpAndSettle();
      expect(find.byType(EditableText).hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'an idle small phone leaves room for the playlist toolbar and add action',
    (tester) async {
      await setViewport(tester, const Size(320, 568));
      var adds = 0;
      await tester.pumpWidget(
        _app(
          theme: AppTheme.light,
          state: const RoomShellState(
            roomName: 'Friday Cinema Club',
            hasCurrentPlayback: false,
            canControlPlayback: true,
            hasCurrentUser: true,
            canManageRoom: true,
          ),
          callbacks: RoomShellCallbacks(
            back: () {},
            stopPlayback: () {},
            openRoomSettings: () {},
          ),
          secondary: Column(
            children: [
              // Room header and tabs, two lines of actions, then search.
              const SizedBox(height: 124 + 102 + 64),
              Expanded(
                child: PlaylistEmptyState(compact: true, onAdd: () => adds++),
              ),
            ],
          ),
        ),
      );
      await tester.pumpAndSettle();
      final add = find.text('Add media');
      expect(add.hitTestable(), findsOneWidget);
      await tester.tap(add);
      expect(adds, 1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a phone keyboard leaves the chat composer visible while typing',
    (tester) async {
      await setViewport(tester, const Size(390, 844));
      await tester.pumpWidget(interactiveRoom());
      await tester.pumpAndSettle();
      final editor = find.byType(EditableText);
      await tester.enterText(editor, 'Friday at eight');
      tester.view.viewInsets = const FakeViewPadding(bottom: 320);
      await tester.pumpWidget(interactiveRoom(keyboard: 320));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(tester.getBottomLeft(editor).dy, lessThanOrEqualTo(844 - 320));
      expect(editor.hitTestable(), findsOneWidget);
      expect(tester.widget<EditableText>(editor).focusNode.hasFocus, isTrue);
      expect(find.text('Friday at eight'), findsOneWidget);
    },
  );

  testWidgets(
    'a short desktop window leaves enough height for the collaboration tools',
    (tester) async {
      await setViewport(tester, const Size(1200, 360));
      await tester.pumpWidget(interactiveRoom());
      await tester.pumpAndSettle();
      final panel = tester.getRect(
        find.byKey(const Key('collaboration_panel')),
      );
      expect(panel.height, greaterThanOrEqualTo(420));
      await tester.ensureVisible(find.byType(EditableText));
      await tester.pumpAndSettle();
      expect(find.byType(EditableText).hitTestable(), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a landscape phone can switch between video and collaboration without dragging on the video',
    (tester) async {
      await setViewport(tester, const Size(932, 430));
      tester.view.padding = const FakeViewPadding(left: 47, right: 47);
      await tester.pumpWidget(interactiveRoom());
      await tester.pumpAndSettle();
      final player = find.byKey(const Key('video_surface'));
      final panel = find.byKey(const Key('collaboration_panel'));
      final initial = tester.getRect(player);
      expect(initial.left, 47);
      expect(initial.right, 932 - 47);
      expect(tester.getTopLeft(panel).dy, greaterThanOrEqualTo(430));
      await tester.tap(byAppTooltip('Room collaboration'));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(panel).dy, closeTo(initial.top, 1));
      await tester.tap(byAppTooltip('Video'));
      await tester.pumpAndSettle();
      expect(tester.getRect(player), initial);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('room shell keeps video and collaboration usable across widths', (
    tester,
  ) async {
    for (final size in const [
      Size(390, 844),
      Size(834, 1194),
      Size(1440, 900),
    ]) {
      await setViewport(tester, size);
      await tester.pumpWidget(
        _app(
          state: const RoomShellState(
            roomName: 'Friday Cinema Club',
            hasCurrentPlayback: true,
            canControlPlayback: true,
            hasCurrentUser: true,
            canManageRoom: true,
          ),
          callbacks: RoomShellCallbacks(
            back: () {},
            stopPlayback: () {},
            openRoomSettings: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const Key('video_surface')), findsOneWidget);
      expect(find.byKey(const Key('collaboration_panel')), findsOneWidget);
      expect(tester.takeException(), isNull, reason: 'viewport: $size');
    }
  });

  for (final brightness in Brightness.values) {
    testWidgets(
      'room prioritizes the video and retains actions in $brightness',
      (tester) async {
        addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
        for (final (size, scale) in [
          (const Size(320, 568), 2.0),
          (const Size(390, 844), 1.0),
          (const Size(932, 430), 1.0),
          (const Size(1440, 900), 1.0),
        ]) {
          await setViewport(tester, size);
          tester.platformDispatcher.textScaleFactorTestValue = scale;
          await tester.pumpWidget(
            _app(
              theme: brightness == Brightness.dark
                  ? AppTheme.dark
                  : AppTheme.light,
              state: const RoomShellState(
                roomName: 'Friday Cinema Club · Double Feature',
                hasCurrentPlayback: true,
                canControlPlayback: true,
                hasCurrentUser: true,
                canManageRoom: true,
              ),
              callbacks: RoomShellCallbacks(
                back: () {},
                stopPlayback: () {},
                openRoomSettings: () {},
              ),
            ),
          );
          await tester.pumpAndSettle();
          final video = tester.getRect(find.byKey(const Key('video_surface')));
          final panel = tester.getRect(
            find.byKey(const Key('collaboration_panel')),
          );
          if (size.width < 600) {
            expect(video.width, size.width);
            expect(video.height, closeTo(size.width * 9 / 16, 0.1));
            expect(panel.top, video.bottom);
          } else if (size.height < 500) {
            expect(panel.top, greaterThanOrEqualTo(video.bottom));
            expect(video.height, greaterThan(size.height * 0.7));
          } else {
            expect(video.width, greaterThan(size.width * 0.68));
            expect(panel.left, greaterThan(video.right));
            expect(panel.width, inInclusiveRange(320, 400));
            expect(panel.top, video.top);
          }
          expect(byAppTooltip('Room settings').hitTestable(), findsOneWidget);
          expect(byAppTooltip('Stop playback').hitTestable(), findsOneWidget);
          expect(tester.takeException(), isNull);
        }
      },
    );
  }

  testWidgets(
    'room shell exposes only commands allowed by presentation state',
    (tester) async {
      await setViewport(tester, const Size(390, 844));
      var backs = 0;
      var stops = 0;
      var settings = 0;
      await tester.pumpWidget(
        _app(
          state: const RoomShellState(
            roomName: 'Friday Cinema Club',
            hasCurrentPlayback: true,
            canControlPlayback: true,
            hasCurrentUser: true,
            canManageRoom: false,
          ),
          callbacks: RoomShellCallbacks(
            back: () => backs += 1,
            stopPlayback: () => stops += 1,
            openRoomSettings: () => settings += 1,
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(byAppTooltip('Back'));
      await tester.tap(byAppTooltip('Stop playback'));
      await tester.tap(byAppTooltip('Room settings'));
      await tester.pumpAndSettle();
      expect((backs, stops, settings), (1, 1, 1));

      await tester.pumpWidget(
        _app(
          state: const RoomShellState(
            roomName: 'Friday Cinema Club',
            hasCurrentPlayback: false,
            canControlPlayback: false,
            hasCurrentUser: false,
            canManageRoom: false,
          ),
          callbacks: RoomShellCallbacks(
            back: () {},
            stopPlayback: () {},
            openRoomSettings: () {},
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(byAppTooltip('Stop playback'), findsNothing);
      expect(byAppTooltip('Room settings'), findsNothing);
    },
  );

  testWidgets('room shell reacts to live permission state changes', (
    tester,
  ) async {
    await setViewport(tester, const Size(1024, 768));
    final state = ValueNotifier(
      const RoomShellState(
        roomName: 'Permission room',
        hasCurrentPlayback: true,
        canControlPlayback: false,
        hasCurrentUser: true,
        canManageRoom: false,
      ),
    );
    addTearDown(state.dispose);

    await tester.pumpWidget(
      ValueListenableBuilder<RoomShellState>(
        valueListenable: state,
        builder: (context, value, _) => _app(
          state: value,
          callbacks: RoomShellCallbacks(
            back: () {},
            stopPlayback: () {},
            openRoomSettings: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(byAppTooltip('Stop playback'), findsNothing);
    expect(byAppTooltip('Room settings'), findsOneWidget);
    expect(find.byIcon(Icons.lock_outline_rounded), findsOneWidget);

    state.value = const RoomShellState(
      roomName: 'Permission room',
      hasCurrentPlayback: true,
      canControlPlayback: true,
      hasCurrentUser: true,
      canManageRoom: true,
    );
    await tester.pump();

    expect(byAppTooltip('Stop playback'), findsOneWidget);
    expect(find.byIcon(Icons.tune_rounded), findsOneWidget);
    expect(find.byIcon(Icons.lock_outline_rounded), findsNothing);

    state.value = const RoomShellState(
      roomName: 'Permission room',
      hasCurrentPlayback: true,
      canControlPlayback: false,
      hasCurrentUser: false,
      canManageRoom: false,
    );
    await tester.pump();

    expect(byAppTooltip('Stop playback'), findsNothing);
    expect(byAppTooltip('Room settings'), findsNothing);
  });
}
