import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/l10n/l10n.dart';
import 'package:synctv_app/features/room/presentation/widgets/playback_empty_state.dart';

void main() {
  for (final locale in ['zh', 'en']) {
    for (final size in [
      const Size(320, 180),
      const Size(240, 135),
      const Size(960, 540),
    ]) {
      testWidgets('loading $locale $size', (t) async {
        await t.binding.setSurfaceSize(size);
        addTearDown(() => t.binding.setSurfaceSize(null));
        t.platformDispatcher.textScaleFactorTestValue = 1.8;
        addTearDown(t.platformDispatcher.clearTextScaleFactorTestValue);
        Widget stage(
          String? title, {
          int id = 1,
          bool permitted = true,
          bool error = false,
        }) => MaterialApp(
          locale: Locale(locale),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: PlaybackEmptyState(
              key: ValueKey(id),
              roomName: 'Room',
              error: error ? 'Gone' : null,
              loading: true,
              hasPlayback: permitted,
              loadingTitle: title,
            ),
          ),
        );
        final title = '午夜剧场 · 第二集 · ${'A long episode title ' * 14}';
        await t.pumpWidget(stage(title));
        expect(find.text(title.trim()), findsOneWidget);
        await t.pump(const Duration(milliseconds: 4999));
        expect(find.textContaining('0:04'), findsNothing);
        await t.pump(const Duration(milliseconds: 1));
        expect(find.textContaining('0:05'), findsOneWidget);
        await t.pumpWidget(stage(title));
        await t.pump(const Duration(seconds: 58));
        expect(find.textContaining('1:03'), findsOneWidget);
        await t.pumpWidget(stage(title, id: 2));
        expect(find.textContaining('1:03'), findsNothing);
        for (final hidden in [
          'https://media.test/path?sig=fixture',
          '/test?sig=fixture',
          'a/b?any=fixture',
          'id&one=fixture',
        ]) {
          await t.pumpWidget(stage(hidden, id: 3));
          expect(find.text(hidden), findsNothing);
        }
        await t.pumpWidget(stage(title, permitted: false));
        expect(find.text(title.trim()), findsNothing);
        await t.pumpWidget(stage(title, error: true));
        expect(find.text(title.trim()), findsNothing);
        expect(find.text('Gone'), findsOneWidget);
        await t.pumpWidget(const SizedBox());
        await t.pump(const Duration(seconds: 6));
        expect(t.takeException(), isNull);
      });
    }
  }
}
