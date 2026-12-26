import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/core/presentation/widgets/app_form_controls.dart';
import 'package:synctv_app/features/room/presentation/room_screen.dart';
import 'package:synctv_app/features/room/presentation/room_shell_view.dart';
import 'package:synctv_app/features/room/presentation/widgets/playlist_search_field.dart';
import 'package:synctv_app/l10n/l10n.dart';

import '../../../test_app.dart';

void main() {
  for (final scale in [1.0, 2.0]) {
    testWidgets('playlist controls fit a 320px panel at ${scale}x', (
      tester,
    ) async {
      final search = TextEditingController();
      addTearDown(search.dispose);
      final calls = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: buildThemedTestApp,
          home: Scaffold(
            body: SizedBox(
              width: 320,
              height: scale == 1 ? 308 : 540,
              child: MediaQuery(
                data: MediaQueryData(textScaler: TextScaler.linear(scale)),
                child: RoomCollaborationPanel(
                  members: 3,
                  guests: 2,
                  onInvite: () => calls.add('invite'),
                  tabs: RoomCollaborationTabBar(
                    labels: const ['Chat', 'Playlist', 'Members'],
                    icons: const [Icons.chat, Icons.playlist_play, Icons.group],
                    selectedIndex: 1,
                    enabled: const [true, true, true],
                    onSelected: (_) {},
                  ),
                  child: Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(8, 8, 8, 6),
                        child: Column(
                          children: [
                            RoomPlaylistToolbar(
                              title: 'Playlist',
                              actions: [
                                for (final icon in [
                                  Icons.refresh,
                                  Icons.list,
                                  Icons.add,
                                  Icons.delete,
                                  Icons.checklist,
                                ])
                                  AppIconButton(
                                    icon: icon,
                                    tooltip: 'Action',
                                    onPressed: () => calls.add('action'),
                                  ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            PlaylistSearchField(
                              controller: search,
                              label: 'Search media or playlists',
                              onSearch: () {},
                            ),
                          ],
                        ),
                      ),
                      const Spacer(),
                      Builder(
                        builder: (context) => AppPaginationBar.page(
                          context: context,
                          page: 1,
                          pageSize: 100,
                          total: 200,
                          onPrevious: null,
                          onNext: () {},
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester.getSize(find.byType(RoomPlaylistToolbar)).height,
        lessThanOrEqualTo(48),
      );
      await tester.tap(find.byIcon(Icons.link_rounded));
      await tester.tap(find.byIcon(Icons.checklist));
      expect(calls, ['invite', 'action']);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'compact movie rows keep keyboard activation, selection and current item distinct',
    (tester) async {
      final calls = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          builder: buildThemedTestApp,
          locale: const Locale('en'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: SizedBox(
              width: 320,
              child: Column(
                children: [
                  for (final n in [1, 2, 3])
                    RoomPlaylistRow(
                      title: 'Episode $n',
                      meta: 'Video',
                      number: n,
                      icon: Icons.movie_rounded,
                      accent: Colors.red,
                      current: n == 2,
                      selected: n == 3,
                      onTap: n == 2 ? null : () => calls.add('play $n'),
                      onLongPress: () => calls.add('select $n'),
                    ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('01'), findsOneWidget);
      expect(find.text('02'), findsNothing);
      expect(find.byIcon(Icons.graphic_eq_rounded), findsOneWidget);
      expect(
        tester
            .widgetList<ListTile>(find.byType(ListTile))
            .map((tile) => tile.selected),
        [false, false, true],
      );
      Focus.of(tester.element(find.text('Episode 1'))).requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.tap(find.text('Episode 2'));
      await tester.longPress(find.text('Episode 3'));
      expect(calls, ['play 1', 'select 3']);
      expect(tester.takeException(), isNull);
    },
  );
}
