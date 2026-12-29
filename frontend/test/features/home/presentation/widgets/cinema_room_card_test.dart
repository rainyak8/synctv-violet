import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/l10n/l10n.dart';
import 'package:synctv_app/src/generated/proto/client.pbenum.dart'
    as client_enum;
import 'package:synctv_app/core/presentation/widgets/app_form_controls.dart';
import 'package:synctv_app/core/presentation/media_title.dart';
import 'package:synctv_app/core/presentation/widgets/cinema_backdrop.dart';
import 'package:synctv_app/features/home/presentation/widgets/cinema_room_card.dart';

import '../../../../test_app.dart';

Widget _app(Widget child, {double height = 318, double textScale = 1}) {
  return MaterialApp(
    builder: buildThemedTestApp,
    locale: const Locale('en'),
    supportedLocales: AppLocalizations.supportedLocales,
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    theme: ThemeData(
      colorScheme: ColorScheme.fromSeed(seedColor: Colors.green),
    ),
    home: Scaffold(
      body: MediaQuery(
        data: MediaQueryData(textScaler: TextScaler.linear(textScale)),
        child: SizedBox(width: 340, height: height, child: child),
      ),
    ),
  );
}

CinemaRoomCard _card({
  client_enum.RoomDiscoveryAccess access =
      client_enum.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_UNSPECIFIED,
  int onlineMemberCount = 4,
  int onlineGuestCount = 3,
  bool isOwner = false,
  bool joined = false,
  bool canJoin = false,
  bool favoriteLoading = false,
  bool creatorBlocked = false,
  VoidCallback? onTap,
  VoidCallback? onFavoritePressed,
  String description = '',
}) {
  return CinemaRoomCard(
    roomName: 'Open cinema',
    description: description,
    onlineMemberCount: onlineMemberCount,
    onlineGuestCount: onlineGuestCount,
    discoveryAccess: access,
    isOwner: isOwner,
    joined: joined,
    canJoin: canJoin,
    favoriteLoading: favoriteLoading,
    creatorBlocked: creatorBlocked,
    onTap: onTap,
    onFavoritePressed: onFavoritePressed,
  );
}

void main() {
  testWidgets('room art immediately yields to text on access loss', (
    tester,
  ) async {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder);
    final picture = recorder.endRecording();
    final image = picture.toImageSync(160, 90);
    picture.dispose();
    addTearDown(image.dispose);
    Widget card({
      bool banned = false,
      bool blocked = false,
      bool joined = true,
    }) => _app(
      CinemaRoomCard(
        roomName: 'Open cinema',
        joined: joined,
        media: const MediaTitle('Our series', episode: 'S01E02'),
        artwork: (image: image, sourceLabel: 'Video frame'),
        onlineMemberCount: 2,
        onlineGuestCount: 0,
        creatorBlocked: blocked,
        isBanned: banned,
        onTap: () {},
      ),
      height: 216,
    );
    final frame = find.byWidgetPredicate(
      (widget) => widget is RawImage && widget.image == image,
    );
    for (final restricted in [
      card(banned: true),
      card(blocked: true),
      card(joined: false),
    ]) {
      await tester.pumpWidget(card());
      expect(frame, findsOneWidget);
      expect(find.text('Our series'), findsOneWidget);
      expect(find.text('S01E02'), findsOneWidget);
      expect(find.byType(CinemaBackdrop), findsNothing);
      await tester.pumpWidget(restricted);
      expect(frame, findsNothing);
      expect(find.text('Our series'), findsNothing);
      expect(find.text('S01E02'), findsNothing);
      expect(find.byType(CinemaBackdrop), findsOneWidget);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('episode remains visible on compact and detailed cards', (
    tester,
  ) async {
    for (final height in [184.0, 318.0]) {
      await tester.pumpWidget(
        _app(
          CinemaRoomCard(
            roomName: 'Our cinema',
            media: MediaTitle('Long series title ' * 10, episode: 'S01E02'),
            joined: true,
            onlineMemberCount: 1,
            onlineGuestCount: 0,
            onTap: () {},
          ),
          height: height,
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Our cinema'), findsOneWidget);
      expect(find.text('S01E02'), findsOneWidget);
      final code = tester.getRect(find.text('S01E02'));
      expect(code.right, lessThanOrEqualTo(340));
      expect(code.bottom, lessThanOrEqualTo(height));
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('billboard identifies the episode and its room', (tester) async {
    await tester.pumpWidget(
      _app(
        CinemaRoomCard(
          spotlight: true,
          roomName: 'Two seats',
          media: const MediaTitle('午夜的倾心旋律', year: '2026', episode: 'S01E01'),
          joined: true,
          onlineMemberCount: 2,
          onlineGuestCount: 0,
          onTap: () {},
        ),
        height: 540,
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('午夜的倾心旋律'), findsOneWidget);
    expect(find.textContaining('Two seats'), findsOneWidget);
    expect(find.text('2026  ·  S01E01'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a hovered poster offers a play cue only when actionable', (
    tester,
  ) async {
    var opens = 0;
    await tester.pumpWidget(_app(_card(onTap: () => opens++), height: 216));
    final play = find.byIcon(Icons.play_arrow_rounded);
    final cue = find.ancestor(of: play, matching: find.byType(AnimatedOpacity));
    expect(tester.widget<AnimatedOpacity>(cue.first).opacity, 0);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(500, 400));
    addTearDown(mouse.removePointer);
    await mouse.moveTo(const Offset(140, 78));
    await tester.pumpAndSettle();
    expect(tester.widget<AnimatedOpacity>(cue.first).opacity, 1);
    await tester.tapAt(tester.getCenter(play));
    expect(opens, 1);
    await tester.pumpWidget(_app(_card(), height: 216));
    await tester.pumpAndSettle();
    expect(play, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'a room preview reveals its description without moving the rail',
    (tester) async {
      const synopsis = 'Documentaries from the deep ocean.';
      await tester.pumpWidget(
        _app(
          MediaQuery(
            data: const MediaQueryData(size: Size(1366, 768)),
            child: _card(onTap: () {}, description: synopsis),
          ),
          height: 186,
        ),
      );
      final card = find.byType(CinemaRoomCard);
      final initial = tester.getRect(card);
      expect(find.text(synopsis), findsNothing);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(500, 400));
      addTearDown(mouse.removePointer);
      await mouse.moveTo(tester.getCenter(card));
      await tester.pumpAndSettle();
      expect(find.text(synopsis), findsOneWidget);
      expect(tester.getRect(card), initial);
      await mouse.moveTo(const Offset(500, 400));
      await tester.pumpAndSettle();
      expect(find.text(synopsis), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      expect(find.text(synopsis), findsOneWidget);
      expect(tester.getRect(card), initial);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('touch details on the rail never enter or favorite a room', (
    tester,
  ) async {
    var opens = 0;
    var stars = 0;
    final description = ('A full room description. ' * 40).trim();
    Widget card({bool blocked = false}) => _app(
      _card(
        joined: true,
        creatorBlocked: blocked,
        description: description,
        onTap: () => opens++,
        onFavoritePressed: () => stars++,
      ),
      height: 184,
    );
    await tester.pumpWidget(card());
    final info = find.byIcon(Icons.info_outline);
    await tester.tap(info);
    await tester.pumpAndSettle();
    expect(find.widgetWithText(AppDialog, description), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    expect(find.byType(AppDialog), findsNothing);
    expect(opens, 0);
    expect(stars, 0);
    await tester.pumpWidget(card(blocked: true));
    expect(info, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'phone artwork keeps a wide frame above the action and drops it immediately',
    (tester) async {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder);
      final picture = recorder.endRecording();
      final image = picture.toImageSync(160, 90);
      picture.dispose();
      addTearDown(image.dispose);
      Widget spotlight({required bool active}) => _app(
        CinemaRoomCard(
          spotlight: true,
          roomName: 'Cinema',
          joined: true,
          onlineMemberCount: 1,
          onlineGuestCount: 0,
          artwork: active ? (image: image, sourceLabel: 'Video frame') : null,
          onTap: () {},
        ),
        height: 540,
      );
      await tester.pumpWidget(spotlight(active: true));
      final frame = find.byWidgetPredicate(
        (widget) => widget is RawImage && widget.image == image,
      );
      expect(tester.getSize(frame), const Size.square(340));
      expect(
        tester.getRect(frame).bottom,
        lessThan(tester.getRect(find.byType(AppOverlayActionButton)).top),
      );
      expect(find.text('Video frame'), findsOneWidget);
      await tester.pumpWidget(spotlight(active: false));
      expect(frame, findsNothing);
      expect(find.text('Video frame'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a late portrait preserves actions and loses its credit with access',
    (tester) async {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder);
      final picture = recorder.endRecording();
      final image = picture.toImageSync(100, 150);
      picture.dispose();
      addTearDown(image.dispose);
      addTearDown(tester.view.reset);
      const source = 'Video still';
      for (final (width, height, scale) in [
        (1366.0, 768.0, 1.0),
        (568.0, 320.0, 1.0),
        (480.0, 320.0, 1.0),
        (320.0, 568.0, 1.6),
      ]) {
        tester.view
          ..physicalSize = Size(width, height)
          ..devicePixelRatio = 1;
        Widget card({bool loaded = true, bool blocked = false}) => MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: MediaQuery(
              data: MediaQueryData(
                size: Size(width, height),
                padding: width == 480
                    ? const EdgeInsets.fromLTRB(47, 0, 47, 18)
                    : EdgeInsets.zero,
                textScaler: TextScaler.linear(scale),
              ),
              child: SingleChildScrollView(
                child: ConstrainedBox(
                  constraints: BoxConstraints(minHeight: height),
                  child: CinemaRoomCard(
                    spotlight: true,
                    roomName: 'Friday Cinema Club',
                    creatorName: 'Evelyn',
                    creatorBlocked: blocked,
                    description:
                        'A weekly pick for people who love great films.',
                    joined: true,
                    onlineMemberCount: 32,
                    onlineGuestCount: 0,
                    artwork: loaded
                        ? (image: image, sourceLabel: source)
                        : null,
                    onTap: () {},
                    onFavoritePressed: () {},
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpWidget(card(loaded: false));
        final button = find.byType(AppOverlayActionButton);
        final original = tester.getRect(button);
        await tester.pumpWidget(card());
        expect(tester.getRect(button), original);
        expect(find.text(source), findsOneWidget);
        expect(
          tester.getRect(find.text(source)).top,
          greaterThan(original.bottom),
        );
        final frame = find.byType(RawImage);
        expect(tester.widget<RawImage>(frame).fit, BoxFit.contain);
        if (width > height) {
          final poster = tester.getRect(frame);
          expect(poster.left, greaterThan(tester.getRect(button).right));
          expect(poster.width / poster.height, closeTo(2 / 3, 0.01));
          if (width == 480) expect(poster.right, lessThanOrEqualTo(433));
        }
        await tester.pumpWidget(card(blocked: true));
        expect(frame, findsNothing);
        expect(find.text(source), findsNothing);
        expect(tester.takeException(), isNull);
      }
    },
  );

  testWidgets('only a clipped description adds a reading action', (
    tester,
  ) async {
    final title = 'Friday screening ' * 5;
    Widget card(String description) => _app(
      SingleChildScrollView(
        child: CinemaRoomCard(
          spotlight: true,
          roomName: title,
          description: description,
          joined: true,
          onlineMemberCount: 8,
          onlineGuestCount: 2,
          onTap: () {},
        ),
      ),
      height: 500,
    );
    for (final short in ['', 'Just one line']) {
      await tester.pumpWidget(card(short));
      await tester.pumpAndSettle();
      expect(find.byIcon(Icons.info_outline_rounded), findsNothing);
    }
    final description = ('Our weekly screening. ' * 80).trim();
    await tester.pumpWidget(card(description));
    await tester.pumpAndSettle();
    final info = find.byIcon(Icons.info_outline_rounded);
    await tester.ensureVisible(info);
    final primary = find.byType(AppOverlayActionButton);
    Focus.of(tester.element(info)).requestFocus();
    await tester.pumpAndSettle();
    final original = tester.getRect(primary);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    final body = find.text(description);
    final initial = tester.getTopLeft(body);
    await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(body).dy, lessThan(initial.dy));
    expect(tester.getRect(primary), original);
    await tester.sendKeyEvent(LogicalKeyboardKey.pageUp);
    await tester.pumpAndSettle();
    expect(tester.getTopLeft(body).dy, closeTo(initial.dy, .1));
    await tester.pumpWidget(card('Now much shorter'));
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.close_rounded), findsNothing);
    expect(info, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ultrawide spotlights preserve the scene and the action target', (
    tester,
  ) async {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder);
    final picture = recorder.endRecording();
    final image = picture.toImageSync(320, 180);
    picture.dispose();
    addTearDown(image.dispose);
    addTearDown(tester.view.reset);
    for (final size in const [
      Size(1366, 445),
      Size(2560, 600),
      Size(3840, 900),
    ]) {
      tester.view
        ..physicalSize = size
        ..devicePixelRatio = 1;
      Widget card({required bool loaded}) => MaterialApp(
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox.expand(
            child: CinemaRoomCard(
              roomName: 'Two seats',
              joined: true,
              spotlight: true,
              onlineMemberCount: 0,
              onlineGuestCount: 0,
              artwork: loaded
                  ? (image: image, sourceLabel: 'Video still')
                  : null,
              onTap: () {},
            ),
          ),
        ),
      );
      await tester.pumpWidget(card(loaded: false));
      final play = find.byType(AppOverlayActionButton);
      final before = tester.getRect(play);
      await tester.pumpWidget(card(loaded: true));
      final frame = tester.getRect(find.byType(RawImage));
      expect(frame.width / frame.height, closeTo(16 / 9 * 1.16, .01));
      expect(frame.center.dx, greaterThan(size.width * .5));
      expect(frame.right, lessThanOrEqualTo(size.width));
      expect(tester.getRect(play), before);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('wide spotlight stills keep their framing above phone actions', (
    tester,
  ) async {
    const source = 'Video still';
    Widget card([ui.Image? image]) => _app(
      CinemaRoomCard(
        spotlight: true,
        navigationInset: 112,
        roomName: 'Rain',
        joined: true,
        onlineMemberCount: 2,
        onlineGuestCount: 0,
        artwork: image == null ? null : (image: image, sourceLabel: source),
        onTap: () {},
      ),
      height: 530,
    );
    final primary = find.byType(AppOverlayActionButton);
    await tester.pumpWidget(card());
    await tester.pumpAndSettle();
    final bounds = tester.getRect(primary);
    for (final (width, height, ratio) in [
      (250, 100, 16 / 9),
      (160, 90, 16 / 9),
      (120, 90, 4 / 3),
      (100, 100, 1.0),
    ]) {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder);
      final picture = recorder.endRecording();
      final image = picture.toImageSync(width, height);
      picture.dispose();
      addTearDown(image.dispose);
      await tester.pumpWidget(card(image));
      await tester.pumpAndSettle();
      final frame = tester.getRect(find.byType(RawImage));
      expect(frame.width / frame.height, closeTo(ratio, .01));
      expect(frame.width, 340);
      expect(frame.bottom, lessThan(bounds.top));
      expect(tester.getRect(primary), bounds);
      expect(find.text(source), findsOneWidget);
    }
    expect(tester.takeException(), isNull);
  });

  testWidgets('a truncated spotlight title can be read without entering', (
    tester,
  ) async {
    const title = 'The last train from the northern station after Friday night';
    var opens = 0;
    var holds = 0;
    Widget card({
      String name = title,
      String description = '',
      bool blocked = false,
      bool banned = false,
    }) => _app(
      SingleChildScrollView(
        child: CinemaRoomCard(
          spotlight: true,
          roomName: name,
          description: description,
          joined: true,
          creatorBlocked: blocked,
          isBanned: banned,
          onlineMemberCount: 8,
          onlineGuestCount: 2,
          onTap: () => opens++,
          onLongPress: () => holds++,
        ),
      ),
      height: 550,
    );
    final expand = find.byIcon(Icons.expand_more_rounded);
    final titleText = find.text(title);
    final primary = find.byType(AppOverlayActionButton);
    for (final description in ['', 'Weekly']) {
      await tester.pumpWidget(card(description: description));
      await tester.pumpAndSettle();
      expect(expand, findsOneWidget);
      await tester.ensureVisible(expand);
      Focus.of(tester.element(expand)).requestFocus();
      await tester.pumpAndSettle();
      final bounds = tester.getRect(primary);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(titleText).maxLines, isNull);
      final top = tester.getTopLeft(titleText);
      await tester.tapAt(top + const Offset(12, 12));
      await tester.longPressAt(top + const Offset(12, 12));
      await tester.sendKeyEvent(LogicalKeyboardKey.pageDown);
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(titleText).dy, lessThan(top.dy));
      expect(tester.getRect(primary), bounds);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(titleText).maxLines, 2);
      expect(Focus.of(tester.element(expand)).hasFocus, isTrue);
      expect(opens, 0);
      expect(holds, 0);
    }
    await tester.tap(expand);
    await tester.pumpAndSettle();
    expect(find.byIcon(Icons.close_rounded), findsOneWidget);
    for (final updated in [
      card(name: 'Rain'),
      card(banned: true),
      card(blocked: true),
      card(description: 'Friday. ' * 20),
    ]) {
      await tester.pumpWidget(updated);
      await tester.pumpAndSettle();
      expect(expand, findsNothing);
      expect(find.byIcon(Icons.close_rounded), findsNothing);
    }
    expect(find.byIcon(Icons.info_outline_rounded), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('a narrow spotlight keeps the secondary actions together', (
    tester,
  ) async {
    final description = ('A rainy Friday evening. ' * 20).trim();
    for (final scale in [1.0, 1.6, 2.0]) {
      await tester.pumpWidget(
        _app(
          MediaQuery(
            data: MediaQueryData(
              size: const Size(320, 568),
              textScaler: TextScaler.linear(scale),
            ),
            child: SingleChildScrollView(
              child: SizedBox(
                width: 320,
                child: CinemaRoomCard(
                  spotlight: true,
                  roomName: 'Rain',
                  description: description,
                  joined: true,
                  onlineMemberCount: 2,
                  onlineGuestCount: 0,
                  onTap: () {},
                  onFavoritePressed: () {},
                ),
              ),
            ),
          ),
          height: 550,
        ),
      );
      await tester.pumpAndSettle();
      final play = tester.getRect(find.byType(AppOverlayActionButton));
      expect(play.height, inInclusiveRange(48, 145));
      final body = find.text(description);
      expect(tester.widget<Text>(body).maxLines, scale > 1 ? 1 : 2);
      final favorite = tester.getCenter(
        find.byIcon(Icons.bookmark_border_rounded),
      );
      for (final icon in [
        Icons.info_outline_rounded,
        Icons.bookmark_border_rounded,
      ]) {
        final target = tester.getRect(
          find.ancestor(
            of: find.byIcon(icon),
            matching: find.byType(IconButton),
          ),
        );
        expect(target.center.dy, closeTo(favorite.dy, .1));
        if (scale < 2) {
          expect(target.center.dy, closeTo(play.center.dy, .1));
          expect(target.left, greaterThan(play.right));
        } else {
          expect(target.top, greaterThan(play.bottom));
        }
        expect(target.shortestSide, greaterThanOrEqualTo(44));
      }
      final info = find.byIcon(Icons.info_outline_rounded);
      await tester.ensureVisible(info);
      await tester.tap(info);
      await tester.pumpAndSettle();
      expect(tester.widget<Text>(body).maxLines, isNull);
      await tester.tap(find.byIcon(Icons.close_rounded));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('spotlight details read the current room without opening it', (
    tester,
  ) async {
    var opens = 0;
    var holds = 0;
    const title = 'Friday screenings and discussion';
    const description =
        'A weekly pick for people who love great films. '
        'Bring a friend and stay for a post-film discussion.';
    void expectRoomHeading() {
      final data = tester.getSemantics(find.text(title)).getSemanticsData();
      expect(data.flagsCollection.isHeader, isTrue);
      expect(data.label, title);
    }

    Widget card({bool blocked = false}) => _app(
      SingleChildScrollView(
        child: CinemaRoomCard(
          spotlight: true,
          roomName: title,
          description: description,
          joined: true,
          creatorBlocked: blocked,
          onlineMemberCount: 8,
          onlineGuestCount: 2,
          onTap: () => opens++,
          onLongPress: () => holds++,
        ),
      ),
      height: 500,
    );
    await tester.pumpWidget(card());
    await tester.pumpAndSettle();
    final info = find.byIcon(Icons.info_outline_rounded);
    final text = find.text(description);
    expectRoomHeading();
    await tester.ensureVisible(info);
    Focus.of(tester.element(info)).requestFocus();
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(find.text(title)).maxLines, isNull);
    expectRoomHeading();
    expect(tester.widget<Text>(text).maxLines, isNull);
    expect(tester.widget<Text>(text).overflow, TextOverflow.visible);
    expect(find.byIcon(Icons.close_rounded), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(tester.widget<Text>(text).maxLines, 2);
    expectRoomHeading();
    await tester.ensureVisible(info);
    await tester.tap(info);
    await tester.pumpAndSettle();
    await tester.ensureVisible(text);
    await tester.pumpAndSettle();
    await tester.tap(text);
    await tester.longPress(text);
    expect(opens, 0);
    expect(holds, 0);
    await tester.pumpWidget(card(blocked: true));
    expect(info, findsNothing);
    expect(tester.widget<Text>(text).maxLines, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the spotlight has just one keyboard entry for play', (
    tester,
  ) async {
    var opens = 0;
    var stars = 0;
    var holds = 0;
    await tester.pumpWidget(
      _app(
        CinemaRoomCard(
          spotlight: true,
          roomName: 'Cinema',
          joined: true,
          onlineMemberCount: 1,
          onlineGuestCount: 0,
          onTap: () => opens++,
          onFavoritePressed: () => stars++,
          onLongPress: () => holds++,
        ),
        height: 480,
      ),
    );
    for (var i = 0; i < 2; i++) {
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
    }
    expect(opens, 1);
    expect(stars, 1);
    await tester.tapAt(const Offset(90, 80));
    expect(opens, 2);
    await tester.longPressAt(const Offset(90, 80));
    expect(holds, 1);
    expect(opens, 2);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the focused card and favorite can be activated independently', (
    tester,
  ) async {
    var opens = 0;
    var stars = 0;
    await tester.pumpWidget(
      _app(
        _card(
          joined: true,
          onTap: () => opens++,
          onFavoritePressed: () => stars++,
        ),
        height: 216,
      ),
    );
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(opens, 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(stars, 1);
    expect(opens, 1);
  });

  testWidgets(
    'a blocked creator warning clears the title on a short, large-print card',
    (tester) async {
      await tester.pumpWidget(
        _app(
          _card(creatorBlocked: true, description: 'A long description'),
          textScale: 2,
          height: 196,
        ),
      );
      final warning = tester.getRect(find.text('Blocked creator'));
      final title = tester.getRect(find.text('Open cinema'));
      expect(warning.bottom, lessThan(title.top));
      expect(find.text('Online: 7'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('cards retain actions and content at large text sizes', (
    tester,
  ) async {
    for (final height in [196.0, 294.0, 318.0]) {
      await tester.pumpWidget(
        _app(
          _card(
            description: 'A complete room description',
            canJoin: true,
            onTap: () {},
            onFavoritePressed: () {},
          ),
          height: height,
          textScale: 2,
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'card height: $height');
      expect(find.text('Online: 7'), findsOneWidget);
    }
  });

  testWidgets('total presence is shown with a detailed tooltip', (
    tester,
  ) async {
    await tester.pumpWidget(_app(_card()));

    expect(find.text('Online: 7'), findsOneWidget);

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    await mouse.moveTo(tester.getCenter(find.text('Online: 7')));
    await tester.pump(const Duration(milliseconds: 600));

    expect(find.text('Online: 4 members · 3 guests'), findsOneWidget);
    await mouse.removePointer();
  });

  testWidgets('zero guests do not change the total presence presentation', (
    tester,
  ) async {
    await tester.pumpWidget(_app(_card(onlineGuestCount: 0)));

    expect(find.text('Online: 4'), findsOneWidget);

    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer();
    await mouse.moveTo(tester.getCenter(find.text('Online: 4')));
    await tester.pump(const Duration(milliseconds: 600));

    expect(find.text('Online: 4 members · 0 guests'), findsOneWidget);
    await mouse.removePointer();
  });

  testWidgets('guest room has a distinct direct-entry badge', (tester) async {
    await tester.pumpWidget(
      _app(
        _card(
          access: client_enum.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_GUEST,
          canJoin: true,
          onTap: () {},
        ),
      ),
    );

    expect(find.text('Enter as guest'), findsOneWidget);
    final badge = tester.widget<AppBadge>(
      find.widgetWithText(AppBadge, 'Enter as guest'),
    );
    final context = tester.element(find.byType(CinemaRoomCard));
    expect(badge.color, Theme.of(context).colorScheme.tertiary);
  });

  testWidgets('unavailable access overrides joined presentation', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        _card(
          access:
              client_enum.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_UNAVAILABLE,
          joined: true,
        ),
      ),
    );

    expect(find.text('Unavailable'), findsOneWidget);
    expect(find.text('Joined'), findsNothing);
  });

  testWidgets('owned room is identified as created by the current user', (
    tester,
  ) async {
    await tester.pumpWidget(_app(_card(isOwner: true, joined: true)));

    expect(find.text('Created by me'), findsOneWidget);
    expect(find.text('Joined'), findsNothing);
  });

  testWidgets('favorite action is disabled while its request is running', (
    tester,
  ) async {
    var presses = 0;
    await tester.pumpWidget(
      _app(
        _card(
          joined: true,
          favoriteLoading: true,
          onFavoritePressed: () => presses += 1,
        ),
      ),
    );

    final button = tester.widget<AppIconButton>(find.byType(AppIconButton));
    expect(button.loading, isTrue);
    await tester.tap(find.byType(AppIconButton));
    await tester.pump(const Duration(milliseconds: 250));
    expect(presses, 0);
  });

  testWidgets('full card content fits the fixed discovery card height', (
    tester,
  ) async {
    await tester.pumpWidget(
      _app(
        _card(
          description: 'A complete room description',
          canJoin: true,
          onTap: () {},
        ),
      ),
    );

    expect(tester.takeException(), isNull);
  });

  testWidgets('retained room identifies a blocked creator', (tester) async {
    await tester.pumpWidget(_app(_card(creatorBlocked: true)));

    expect(find.text('Blocked creator'), findsOneWidget);
    expect(find.byIcon(Icons.block_rounded), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('compact retained room identifies a blocked creator', (
    tester,
  ) async {
    await tester.pumpWidget(_app(_card(creatorBlocked: true), height: 220));

    expect(find.text('Blocked creator'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('compact card shows total presence', (tester) async {
    await tester.pumpWidget(_app(_card(), height: 240));

    expect(find.text('Online: 7'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });
}
