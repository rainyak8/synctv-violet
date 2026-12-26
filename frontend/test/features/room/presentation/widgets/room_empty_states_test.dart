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
