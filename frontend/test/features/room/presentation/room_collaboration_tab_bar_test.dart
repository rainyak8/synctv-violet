import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/features/room/presentation/room_screen.dart';
import 'package:synctv_app/l10n/l10n.dart';

import '../../../test_app.dart';

void main() {
  for (final brightness in Brightness.values) {
    testWidgets('tab focus follows keyboard navigation in ${brightness.name}', (
      tester,
    ) async {
      final selected = <int>[];
      const labels = ['Chat', 'Playlist', 'Members'];
      await tester.pumpWidget(
        MaterialApp(
          theme: ThemeData(brightness: brightness),
          home: Scaffold(
            body: MediaQuery(
              data: MediaQueryData(
                textScaler: TextScaler.linear(
                  brightness == Brightness.dark ? 2 : 1,
                ),
              ),
              child: RoomCollaborationTabBar(
                labels: labels,
                icons: const [Icons.chat, Icons.playlist_play, Icons.group],
                selectedIndex: 0,
                enabled: const [true, true, true],
                onSelected: selected.add,
              ),
            ),
          ),
        ),
      );
      for (final label in labels) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
        for (final item in labels) {
          final tab = find.bySemanticsLabel(item);
          expect(tab, findsOneWidget);
          final data = tester.getSemantics(tab).getSemanticsData();
          expect(data.role, ui.SemanticsRole.tab);
          expect(
            data.flagsCollection.isFocused,
            item == label ? ui.Tristate.isTrue : ui.Tristate.isFalse,
            reason: item,
          );
          expect(
            data.flagsCollection.isSelected,
            item == 'Chat' ? ui.Tristate.isTrue : ui.Tristate.isFalse,
          );
          expect(data.hasAction(ui.SemanticsAction.tap), isTrue);
        }
      }
      expect(selected, isEmpty);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(selected, [1]);
    });
  }

  testWidgets('collaboration tabs accept taps across the full tab area', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final selected = <int>[];

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        locale: const Locale('en'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SizedBox(
            width: 360,
            height: 56,
            child: RoomCollaborationTabBar(
              labels: const ['Chat', 'Playlist', 'Members'],
              icons: const [
                Icons.chat_bubble_rounded,
                Icons.playlist_play_rounded,
                Icons.group_rounded,
              ],
              selectedIndex: 0,
              enabled: const [true, true, true],
              onSelected: selected.add,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(byAppTooltip('Chat'), findsOneWidget);
    expect(byAppTooltip('Playlist'), findsOneWidget);
    expect(byAppTooltip('Members'), findsOneWidget);
    for (final label in ['Chat', 'Playlist', 'Members']) {
      expect(find.bySemanticsLabel(label), findsOneWidget);
    }

    await tester.tapAt(const Offset(8, 28));
    await tester.tapAt(const Offset(128, 28));
    await tester.tapAt(const Offset(248, 28));
    await tester.pump();

    expect(selected, [0, 1, 2]);
    semantics.dispose();
  });

  testWidgets('disabled collaboration tabs are hidden', (tester) async {
    var selected = 0;

    await tester.pumpWidget(
      MaterialApp(
        builder: buildThemedTestApp,
        home: Scaffold(
          body: SizedBox(
            width: 360,
            height: 56,
            child: RoomCollaborationTabBar(
              labels: const ['Chat', 'Playlist', 'Members'],
              icons: const [
                Icons.chat_bubble_rounded,
                Icons.playlist_play_rounded,
                Icons.group_rounded,
              ],
              selectedIndex: 0,
              enabled: const [true, false, true],
              onSelected: (_) => selected++,
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(byAppTooltip('Chat'), findsOneWidget);
    expect(byAppTooltip('Playlist'), findsNothing);
    expect(byAppTooltip('Members'), findsOneWidget);
    expect(selected, 0);
  });
}
