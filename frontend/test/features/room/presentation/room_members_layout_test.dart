import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/features/room/presentation/room_screen.dart';
import 'package:synctv_app/l10n/l10n.dart';
import 'package:synctv_app/src/generated/proto/common.pbenum.dart' as common;
import 'package:synctv_app/theme/app_theme.dart';

import '../../../test_app.dart';

void main() {
  final options = find.byKey(const ValueKey('room_member_actions-guest'));

  Widget app(
    List<String> calls, {
    bool me = false,
    bool creator = false,
    bool blocked = false,
    bool admin = false,
    bool canManage = false,
    String name = 'Friday',
  }) => MaterialApp(
    builder: buildThemedTestApp,
    theme: AppTheme.dark,
    locale: const Locale('en'),
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(
      body: Column(
        children: [
          RoomMemberRow(
            member: SyncTvUser(
              id: 'guest',
              username: name,
              onlineCount: 1,
              connectionCount: 2,
              role: RoomMembershipRole(
                admin
                    ? common.RoomMemberRole.ROOM_MEMBER_ROLE_ADMIN
                    : common.RoomMemberRole.ROOM_MEMBER_ROLE_MEMBER,
              ),
            ),
            isMe: me,
            isCreator: creator,
            blocked: blocked,
            onMakeAdmin: canManage && !admin
                ? () => calls.add('promote')
                : null,
            onRemoveAdmin: canManage && admin
                ? () => calls.add('demote')
                : null,
            onRemove: canManage ? () => calls.add('remove') : null,
            onReportMember: () => calls.add('report member'),
            onReportUser: () => calls.add('report user'),
            onToggleBlock: () => calls.add(blocked ? 'unblock' : 'block'),
          ),
        ],
      ),
    ),
  );

  testWidgets('my row keeps identity visible without self moderation', (
    tester,
  ) async {
    await tester.pumpWidget(app([], me: true, creator: true, canManage: true));
    expect(find.text('Me'), findsOneWidget);
    expect(find.text('Room owner'), findsOneWidget);
    expect(options, findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'one labelled menu preserves distinct report, moderation and block actions',
    (tester) async {
      final calls = <String>[];
      await tester.pumpWidget(app(calls, canManage: true));
      await tester.pumpAndSettle();
      expect(tester.getSize(options).shortestSide, greaterThanOrEqualTo(44));
      expect(tester.getSize(find.byType(RoomMemberRow)).height, lessThan(86));
      expect(find.byType(MenuItemButton), findsNothing);
      for (final (title, value) in [
        ('Make administrator', 'promote'),
        ('Report member', 'report member'),
        ('Report user', 'report user'),
        ('Block user', 'block'),
        ('Remove member', 'remove'),
      ]) {
        await tester.tap(options);
        await tester.pumpAndSettle();
        expect(find.byType(MenuItemButton), findsNWidgets(5));
        expect(find.text('Remove administrator'), findsNothing);
        await tester.tap(find.widgetWithText(MenuItemButton, title));
        await tester.pumpAndSettle();
        expect(calls, [value]);
        calls.clear();
        expect(find.byType(MenuItemButton), findsNothing);
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'keyboard menu honours live role changes and cannot retain revoked actions',
    (tester) async {
      final calls = <String>[];
      await tester.pumpWidget(app(calls, admin: true, canManage: true));
      await tester.pumpAndSettle();
      expect(find.text('Administrator'), findsOneWidget);
      Focus.of(tester.element(find.byIcon(Icons.more_horiz_rounded)))
          .requestFocus();
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
      expect(find.text('Remove administrator'), findsOneWidget);
      expect(find.text('Make administrator'), findsNothing);
      await tester.pumpWidget(app(calls, admin: true, blocked: true));
      await tester.pumpAndSettle();
      expect(find.text('Remove administrator'), findsNothing);
      expect(find.text('Remove member'), findsNothing);
      expect(calls, isEmpty);
      if (find.byType(MenuItemButton).evaluate().isEmpty) {
        await tester.tap(options);
        await tester.pumpAndSettle();
      }
      expect(find.byType(MenuItemButton), findsNWidgets(3));
      expect(find.text('Block user'), findsNothing);
      await tester.tap(find.text('Unblock user'));
      await tester.pumpAndSettle();
      expect(calls, ['unblock']);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'long names, role badges and enlarged menu labels fit a compact phone',
    (tester) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = const Size(320, 568);
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(
        app(
          [],
          name: 'Friday evening movie club · international',
          blocked: true,
          canManage: true,
        ),
      );
      await tester.pumpAndSettle();
      expect(options.hitTestable(), findsOneWidget);
      await tester.tap(options);
      await tester.pumpAndSettle();
      expect(find.text('Remove member'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
