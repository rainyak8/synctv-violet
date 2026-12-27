import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/core/presentation/widgets/app_form_controls.dart';
import 'package:synctv_app/features/room/presentation/widgets/playback_empty_state.dart';
import 'package:synctv_app/features/room/presentation/widgets/playlist_empty_state.dart';
import 'package:synctv_app/l10n/l10n.dart';
import 'package:synctv_app/theme/violet_mark.dart';

Widget _app(Widget child, double scale, {Size size = const Size(320, 180)}) =>
    MaterialApp(
      locale: const Locale('en'),
      supportedLocales: AppLocalizations.supportedLocales,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      home: Scaffold(
        body: Center(
          child: SizedBox(
            width: size.width,
            height: size.height,
            child: MediaQuery(
              data: MediaQueryData(textScaler: TextScaler.linear(scale)),
              child: child,
            ),
          ),
        ),
      ),
    );

void main() {
  testWidgets('the loading clock stays visible with a long title', (t) async {
    for (final size in const [
      Size(390, 219),
      Size(568, 320),
      Size(280, 158),
      Size(240, 134),
      Size(240, 108),
    ]) {
      await t.pumpWidget(
        _app(
          PlaybackEmptyState(
            key: ValueKey(size),
            loadingTitle: 'An episode with a long title ' * 8,
            loadingAction: (label: 'Return to original', onPressed: () {}),
            error: null,
            loading: true,
            hasPlayback: true,
          ),
          2,
          size: size,
        ),
      );
      await t.pump(const Duration(seconds: 7));
      final label = find.textContaining('0:07');
      final clock = t.getRect(label);
      final frame = t.getRect(find.byType(PlaybackEmptyState));
      final action = t.getRect(
        find.byKey(const Key('playback_loading_quality')),
      );
      expect(clock.top, greaterThanOrEqualTo(frame.top));
      expect(clock.bottom, lessThanOrEqualTo(action.top));
      expect(clock.right, lessThanOrEqualTo(frame.right));
      expect(action.bottom, lessThanOrEqualTo(frame.bottom));
      if (size.height >= 134) {
        expect(action.bottom, lessThanOrEqualTo(frame.bottom - 64));
      }
      expect(t.takeException(), isNull);
    }
  });

  for (final scale in [1.0, 2.0, 3.0]) {
    testWidgets('slow start choice respects the source and queue at $scale', (
      tester,
    ) async {
      var calls = 0;
      Widget stage(int revision, {String? error, bool eligible = true}) => _app(
        PlaybackEmptyState(
          key: ValueKey(revision),
          roomName: 'Cinema',
          loadingTitle: 'https://media.invalid/episode?sig=hidden',
          loadingAction: eligible
              ? (
                  label: 'Switch to 480p',
                  onPressed: () {
                    calls++;
                  },
                )
              : null,
          error: error,
          loading: error == null,
          hasPlayback: true,
        ),
        scale,
        size: const Size(280, 158),
      );
      final action = find.byKey(const Key('playback_loading_quality'));
      await tester.pumpWidget(stage(1));
      await tester.pump(const Duration(milliseconds: 6999));
      expect(action, findsNothing);
      await tester.pump(const Duration(milliseconds: 1));
      expect(action.hitTestable(), findsOneWidget);
      expect(find.textContaining('sig='), findsNothing);
      expect(calls, 0);
      final frame = tester.getRect(find.byType(PlaybackEmptyState));
      expect(
        tester.getRect(action).bottom,
        lessThanOrEqualTo(frame.bottom - 64),
      );
      expect(tester.getRect(action).height, greaterThanOrEqualTo(44));
      await tester.tap(action);
      expect(calls, 1);
      await tester.pumpWidget(stage(2));
      expect(action, findsNothing);
      await tester.pumpWidget(stage(2, eligible: false));
      await tester.pump(const Duration(seconds: 10));
      expect(action, findsNothing);
      await tester.pumpWidget(stage(2, error: 'Unavailable'));
      await tester.pump(const Duration(seconds: 10));
      expect(action, findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'a room cover is limited to the idle stage and uses the local width',
    (tester) async {
      final cover = find.byWidgetPredicate(
        (widget) =>
            widget is DecoratedBox &&
            widget.decoration is BoxDecoration &&
            (widget.decoration as BoxDecoration).image?.image ==
                const AssetImage('assets/artwork/violet-hero.jpg'),
      );
      for (final size in const [Size(720, 480), Size(320, 180)]) {
        await tester.pumpWidget(
          _app(
            const PlaybackEmptyState(
              roomName: 'Cinema',
              error: null,
              loading: false,
              hasPlayback: false,
            ),
            1,
            size: size,
          ),
        );
        await tester.pumpAndSettle();
        expect(cover, findsOneWidget);
        expect(find.text('Waiting for playback'), findsOneWidget);
        expect(
          find.text('Cinema'),
          size.width > 600 ? findsOneWidget : findsNothing,
        );
        expect(tester.takeException(), isNull);
      }
      await tester.pumpWidget(
        _app(
          const PlaybackEmptyState(
            roomName: 'Cinema',
            error: null,
            loading: true,
            hasPlayback: true,
          ),
          1,
        ),
      );
      expect(cover, findsNothing);
    },
  );

  testWidgets(
    'a short playlist exposes the add action without a nested scroll',
    (tester) async {
      var added = false;
      await tester.pumpWidget(
        _app(
          PlaylistEmptyState(compact: true, onAdd: () => added = true),
          1,
          size: const Size(320, 124),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('The playlist is empty'), findsOneWidget);
      expect(find.text('Add media').hitTestable(), findsOneWidget);
      await tester.tap(find.text('Add media'));
      expect(added, isTrue);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('the waiting mark gives way to progress and retry', (
    tester,
  ) async {
    var retries = 0;
    Widget stage({bool loading = false, String? error}) => _app(
      PlaybackEmptyState(
        roomName: 'Cinema',
        error: error,
        loading: loading,
        hasPlayback: loading || error != null,
        onReload: () => retries++,
      ),
      1,
    );
    await tester.pumpWidget(stage());
    await tester.pumpAndSettle();
    expect(find.byType(VioletMark), findsOneWidget);
    expect(find.text('Waiting for playback'), findsOneWidget);
    await tester.pumpWidget(stage(loading: true));
    expect(find.byType(VioletMark), findsNothing);
    expect(find.byType(AppLoadingIndicator), findsOneWidget);
    await tester.pumpWidget(stage(error: 'Offline'));
    await tester.pumpAndSettle();
    expect(find.byType(AppLoadingIndicator), findsNothing);
    expect(find.text('Offline'), findsOneWidget);
    final reload = find.byIcon(Icons.refresh_rounded);
    await tester.ensureVisible(reload);
    await tester.pumpAndSettle();
    await tester.tap(reload);
    expect(retries, 1);
    expect(tester.takeException(), isNull);
  });

  for (final size in [
    const Size(240, 134),
    const Size(280, 158),
    const Size(390, 219),
    const Size(568, 320),
    const Size(812, 285),
  ]) {
    testWidgets('recovery action pairs survive reload and scale at $size', (
      t,
    ) async {
      final l10n = await AppLocalizations.delegate.load(const Locale('en'));
      final calls = <String>[];
      Widget stage({bool refreshing = false, bool failed = true}) => _app(
        PlaybackEmptyState(
          roomName: 'Cinema',
          error: failed ? l10n.playbackConnectionFailed : null,
          hasPlayback: true,
          loading: !failed,
          refreshing: refreshing,
          onReload: () => calls.add('reload'),
          recoveryAction: (
            label: 'Switch to 480p',
            onPressed: () => calls.add('quality'),
          ),
        ),
        2.5,
        size: size,
      );
      await t.pumpWidget(stage());
      final retry = find.byKey(const Key('playback_retry_source'));
      final quality = find.byKey(const Key('playback_recovery_quality'));
      final frame = t.getRect(find.byType(PlaybackEmptyState));
      for (final button in [retry, quality]) {
        final rect = t.getRect(button.hitTestable());
        expect(rect.height, greaterThanOrEqualTo(44));
        expect(rect.width, greaterThanOrEqualTo(88));
        expect(rect.bottom, lessThanOrEqualTo(frame.bottom - 64));
        expect(rect.top, greaterThan(frame.top));
      }
      expect(
        t.getRect(quality).left - t.getRect(retry).right,
        greaterThanOrEqualTo(8),
      );
      if (size.height < 260) {
        final line = find.textContaining('Could not connect');
        expect(
          t.getRect(line).bottom,
          lessThanOrEqualTo(t.getRect(quality).top),
        );
      }
      await t.tap(retry);
      await t.pumpWidget(stage(refreshing: true));
      expect(find.text(l10n.loading), findsOneWidget);
      final pending = t.widget<RichText>(
        find.descendant(
          of: find.text(l10n.loading),
          matching: find.byType(RichText),
        ),
      );
      final color = pending.text.style!.color!;
      expect(
        1.05 / (color.computeLuminance() + .05),
        greaterThanOrEqualTo(4.5),
      );
      expect(
        t
            .widget<TextButton>(
              find.descendant(of: retry, matching: find.byType(TextButton)),
            )
            .enabled,
        isFalse,
      );
      await t.tap(retry, warnIfMissed: false);
      await t.tap(quality);
      expect(calls, ['reload', 'quality']);
      await t.pumpWidget(stage(failed: false));
      expect(quality, findsNothing);
      expect(retry, findsNothing);
      expect(t.takeException(), isNull);
    });
  }

  testWidgets('recovery action keeps its full target with enlarged labels', (
    t,
  ) async {
    for (final size in [
      const Size(280, 158),
      const Size(320, 180),
      const Size(568, 320),
    ]) {
      var calls = 0;
      await t.pumpWidget(
        _app(
          PlaybackEmptyState(
            roomName: 'Screening',
            error: 'Offline',
            loading: false,
            hasPlayback: true,
            onReload: () => calls++,
          ),
          2.5,
          size: size,
        ),
      );
      final retry = find.widgetWithIcon(TextButton, Icons.refresh_rounded);
      final frame = t.getRect(find.byType(PlaybackEmptyState));
      final rect = t.getRect(retry);
      expect(rect.height, greaterThanOrEqualTo(44));
      expect(rect.bottom, lessThanOrEqualTo(frame.bottom - 64));
      await t.tapAt(rect.topCenter + const Offset(0, 2));
      await t.pump();
      expect(calls, 1);
      expect(t.takeException(), isNull);
    }
  });

  for (final scale in [1.0, 3.0]) {
    testWidgets(
      'retry stays above queue controls while errors scroll at $scale',
      (tester) async {
        var retries = 0;
        await tester.pumpWidget(
          _app(
            PlaybackEmptyState(
              roomName: 'Cinema',
              error: 'This source could not be opened. ' * 10,
              loading: false,
              hasPlayback: true,
              onReload: () => retries++,
            ),
            scale,
          ),
        );
        final retry = find.byIcon(Icons.refresh_rounded);
        final before = tester.getRect(retry);
        final frame = tester.getRect(find.byType(PlaybackEmptyState));
        expect(before.bottom, lessThanOrEqualTo(frame.bottom - 56));
        await tester.drag(find.byType(Scrollable), const Offset(0, -90));
        await tester.pumpAndSettle();
        expect(tester.getRect(retry), before);
        await tester.tap(retry);
        await tester.pump();
        expect(retries, 1);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets('playback error remains readable in a short panel at $scale', (
      tester,
    ) async {
      await tester.pumpWidget(
        _app(
          const PlaybackEmptyState(
            error: 'The media could not be loaded. Check the source address and try again. The server returned an unavailable source.',
            loading: false,
            hasPlayback: false,
          ),
          scale,
        ),
      );
      expect(tester.takeException(), isNull);
      final scroll = tester.state<ScrollableState>(find.byType(Scrollable));
      expect(scroll.position.maxScrollExtent, greaterThan(0));
      await tester.drag(find.byType(PlaybackEmptyState), const Offset(0, -500));
      await tester.pumpAndSettle();
      expect(scroll.position.pixels, greaterThan(0));
      expect(tester.takeException(), isNull);
    });

    testWidgets('empty playlist add action stays reachable at $scale', (
      tester,
    ) async {
      var added = false;
      await tester.pumpWidget(
        _app(PlaylistEmptyState(onAdd: () => added = true), scale),
      );
      expect(tester.takeException(), isNull);
      final add = find.text('Add media');
      await tester.ensureVisible(add);
      await tester.pumpAndSettle();
      await tester.tap(add);
      await tester.pump();
      expect(added, isTrue);
      expect(tester.takeException(), isNull);
    });
  }
}
