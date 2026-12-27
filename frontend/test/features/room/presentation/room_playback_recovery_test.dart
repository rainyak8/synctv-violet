import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/contracts/account_models.dart';
import 'package:synctv_app/contracts/public_models.dart';
import 'package:synctv_app/contracts/room_management_models.dart';
import 'package:synctv_app/contracts/room_media_models.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/core/network/resource_url_resolver.dart';
import 'package:synctv_app/core/presentation/dependency_scope.dart';
import 'package:synctv_app/features/account/application/account_gateway.dart';
import 'package:synctv_app/features/media_library/application/media_library_gateway.dart';
import 'package:synctv_app/features/media_p2p/application/p2p_media_preferences_controller.dart';
import 'package:synctv_app/features/media_p2p/application/p2p_media_runtime.dart';
import 'package:synctv_app/features/media_p2p/domain/p2p_media_preferences.dart';
import 'package:synctv_app/features/media_playback/viewer_quality.dart';
import 'package:synctv_app/features/room/application/danmaku_source.dart';
import 'package:synctv_app/features/room/application/picture_in_picture_controller.dart';
import 'package:synctv_app/features/room/application/playback_mode_preferences_controller.dart';
import 'package:synctv_app/features/room/application/playback_overlay_preferences_controller.dart';
import 'package:synctv_app/features/room/application/player_volume_preferences_controller.dart';
import 'package:synctv_app/features/room/application/realtime_event_log_preferences_controller.dart';
import 'package:synctv_app/features/room/application/room_chat_gateway.dart';
import 'package:synctv_app/features/room/application/room_management_gateway.dart';
import 'package:synctv_app/features/room/application/room_playback_gateway.dart';
import 'package:synctv_app/features/room/application/room_realtime_engine.dart';
import 'package:synctv_app/features/room/application/room_realtime_protocol.dart';
import 'package:synctv_app/features/room/application/room_session_gateway.dart';
import 'package:synctv_app/features/room/application/subtitle_source.dart';
import 'package:synctv_app/features/room/data/protobuf_room_realtime_protocol.dart';
import 'package:synctv_app/features/room/domain/playback_mode_config.dart';
import 'package:synctv_app/features/room/domain/room_realtime.dart';
import 'package:synctv_app/features/room/presentation/room_screen.dart';
import 'package:synctv_app/features/room/presentation/widgets/custom_video_player.dart';
import 'package:synctv_app/features/room/presentation/widgets/playback_empty_state.dart';
import 'package:synctv_app/features/server_settings/application/server_connection_gateway.dart';
import 'package:synctv_app/features/voice/application/voice_chat_session.dart';
import 'package:synctv_app/l10n/l10n.dart';
import 'package:synctv_app/src/generated/proto/client.pb.dart' as pb;
import 'package:synctv_app/src/generated/proto/common.pbenum.dart' as common;
import 'package:synctv_app/theme/app_theme.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart'
    as platform;

void main() {
  final player = find.byType(CustomVideoPlayer);
  final empty = find.byType(PlaybackEmptyState);
  final exit = find.byKey(const Key('empty_playback_exit_fullscreen'));
  const full = Key('playback_fullscreen_button');

  Future<void> step(WidgetTester t, [int ms = 180]) async {
    await t.pump();
    await t.pump(Duration(milliseconds: ms));
    await t.pump();
  }

  Future<void> open(
    WidgetTester t,
    _Room f, {
    bool play = false,
    String episode = 'one',
  }) async {
    t.view.devicePixelRatio = 1;
    t.view.physicalSize = const Size(568, 320);
    t.view.padding = const FakeViewPadding(left: 42, right: 35, bottom: 18);
    final previous = platform.VideoPlayerPlatform.instance;
    addTearDown(() {
      t.view.reset();
      platform.VideoPlayerPlatform.instance = previous;
    });
    await t.pumpWidget(await f.app());
    await step(t);
    f.status(episode, play: play);
    await step(t);
    if (f.signed) {
      // The web runtime may still be waiting on its same-origin lookup.
      await step(t, 3100);
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await step(t);
    }
    expect(f.video.current, 1);
  }

  testWidgets('clock race still shows real deviation in free mode', (t) async {
    final room = _Room()
      ..withChat = true
      ..sharedUrl = true
      ..free = true;
    await open(t, room, episode: 'med_one');
    room.video.ready();
    await step(t, 1000);
    await t
        .widget<CustomVideoPlayer>(player)
        .controller
        .seekTo(const Duration(seconds: 120));
    await step(t, 2500);
    expect(find.textContaining('+74.7s'), findsWidgets);
    await t.pumpWidget(const SizedBox());
    await step(t, 21000);
  });

  for (final oldLocal in [false, true]) {
    testWidgets('clock race older completion after new ack, local=$oldLocal', (
      t,
    ) async {
      final room = _Room()
        ..withChat = true
        ..sharedUrl = true;
      await open(t, room, episode: 'med_one');
      room.video.ready();
      await step(t, 1000);
      final rect = t.getRect(find.byKey(const Key('playback_progress_slider')));
      final old = room.video.holdNextSeek();
      if (oldLocal) {
        await t.tapAt(rect.center);
      } else {
        room.status('med_one', time: 900, op: 'remote');
      }
      await step(t, 100);
      expect(room.video.attempts.last, const Duration(seconds: 900));
      await t.tapAt(
        Offset(rect.center.dx + (rect.width - 24) * .25, rect.center.dy),
      );
      await step(t, 100);
      final sent = room.commands
          .map(pb.ClientMessage.fromBuffer)
          .where((m) => m.hasPlaybackStateUpdate())
          .map((m) => m.playbackStateUpdate);
      expect(sent.single.position, 1350);
      room.status('med_one', time: 1350, op: sent.single.clientOperationId);
      await step(t, 100);
      expect(room.video.positions[1], const Duration(seconds: 1350));
      old.complete();
      await step(t, 100);
      expect(sent.single.position, 1350);
      expect(room.video.positions[1], const Duration(seconds: 1350));
      await t.pumpWidget(const SizedBox());
      await step(t, 21000);
    });
  }

  for (final change in [
    'timer',
    'snapshot',
    'ack',
    'remote',
    'source',
    'revoke',
    'failure',
  ]) {
    testWidgets('clock race after a second seek with $change', (t) async {
      final room = _Room()
        ..withChat = true
        ..sharedUrl = true;
      await open(t, room, episode: 'med_one');
      room.video.ready();
      await step(t, 1000);
      final slider = find.byKey(const Key('playback_progress_slider'));
      List<pb.UpdatePlaybackStateRequest> sent() => room.commands
          .map(pb.ClientMessage.fromBuffer)
          .where((m) => m.hasPlaybackStateUpdate())
          .map((m) => m.playbackStateUpdate)
          .toList();
      final rect = t.getRect(slider);
      final first = room.video.holdNextSeek();
      await t.tapAt(rect.center);
      await step(t, 80);
      expect(room.video.attempts.last, const Duration(seconds: 900));
      if (change == 'ack') {
        first.complete();
        await step(t, 60);
        expect(sent().single.position, 900);
      }
      final second = room.video.holdNextSeek();
      final next = Offset(
        rect.center.dx + (rect.width - 24) * .25,
        rect.center.dy,
      );
      await t.tapAt(next);
      await step(t, 80);
      expect(room.video.attempts.last, const Duration(seconds: 1350));
      if (change != 'ack') first.complete();
      await step(t, 80);
      expect(room.video.positions[1], const Duration(seconds: 900));
      if (change == 'snapshot') room.status('med_one', replay: true);
      if (change == 'ack') {
        room.status('med_one', time: 900, op: sent().single.clientOperationId);
      }
      if (change == 'remote') {
        room.status('med_one', time: 785, op: 'other-user');
      }
      if (change == 'source') room.status('med_two', time: 310);
      if (change == 'revoke') room.revoke();
      await step(t, change == 'timer' ? 4500 : 120);
      if (change == 'timer') {
        expect(find.textContaining('+854.7s'), findsNothing);
      }
      if (change == 'revoke') {
        expect(t.widget<CustomVideoPlayer>(player).canControlPlayback, isFalse);
      }
      if (change == 'remote' || change == 'source') {
        expect(
          room.video.positions[1],
          Duration(seconds: change == 'remote' ? 785 : 310),
        );
      } else {
        expect(room.video.attempts.last, const Duration(seconds: 1350));
      }
      if (change == 'failure') {
        second.completeError(PlatformException(code: 'fixture'));
      } else {
        second.complete();
      }
      await step(t, 150);
      if (change == 'timer') {
        expect(find.textContaining('+854.7s'), findsNothing);
        expect(find.textContaining('0.00s'), findsWidgets);
      }
      final stale = ['remote', 'source', 'revoke', 'failure'].contains(change);
      final positions = sent().map((s) => s.position).toList();
      expect(positions, [if (change == 'ack') 900, if (!stale) 1350]);
      if (change != 'failure') {
        final ms = switch (change) {
          'remote' => 785000,
          'source' => 310000,
          'revoke' => 45300,
          _ => 1350000,
        };
        expect(room.video.positions[1], Duration(milliseconds: ms));
      }
      await step(t, 2500);
      if (change == 'failure') {
        expect(room.video.positions[1], const Duration(milliseconds: 45300));
      }
      await t.pumpWidget(const SizedBox());
      await step(t, 21000);
    });
  }

  for (final change in ['legacy', 'media', 'target', 'mode', 'time']) {
    testWidgets('gesture source on a shared URL changes with $change', (
      t,
    ) async {
      final room = _Room()
        ..withChat = true
        ..sharedUrl = true;
      final id = change == 'legacy' ? 'one' : 'med_one';
      await open(t, room, episode: id);
      room.video.ready();
      await step(t);
      final slider = find.byKey(const Key('playback_progress_slider'));
      expect(t.widget<CustomVideoPlayer>(player).canControlPlayback, isTrue);
      final track = t.getRect(slider);
      final finger = await t.startGesture(
        track.centerLeft + const Offset(48, 0),
      );
      await step(t);
      await finger.moveTo(track.center);
      await step(t);
      final preview = t.widget<Slider>(
        find.descendant(of: slider, matching: find.byType(Slider)),
      );
      expect(preview.value, closeTo(900000, 1));
      expect(room.video.positions[1], const Duration(milliseconds: 45300));
      room.status(
        switch (change) {
          'legacy' => 'two',
          'media' => 'med_two',
          _ => id,
        },
        time: 310,
        targetHash: change == 'target' ? 'second' : '',
        mode: change == 'mode' ? 'backup' : '',
      );
      await step(t);
      expect(room.video.current, 1);
      expect(room.video.positions[1], const Duration(seconds: 310));
      await finger.up();
      await step(t);
      final sent = room.commands
          .map(pb.ClientMessage.fromBuffer)
          .where((m) => m.hasPlaybackStateUpdate())
          .map((m) => m.playbackStateUpdate);
      if (change == 'time') {
        expect(sent.single.expectedMediaId, id);
        expect(sent.single.position, closeTo(900, .01));
        expect(sent.single.playing, isFalse);
        expect(
          sent.single.type,
          pb.PlaybackUpdateType.PLAYBACK_UPDATE_TYPE_SEEK,
        );
      } else {
        expect(sent, isEmpty);
        expect(room.video.positions[1], const Duration(seconds: 310));
      }
      await t.pumpWidget(const SizedBox());
      await step(t, 21000);
    });
  }

  testWidgets(
    'read receipts require visible chat and count only new messages',
    (t) async {
      final f = _Room()..withChat = true;
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await open(t, f);
      f.video.ready();
      t.view.physicalSize = const Size(1280, 768);
      await step(t);
      const toggleKey = Key('room_panel_toggle');
      final toggle = find.byKey(toggleKey);
      Future<void> arrive(
        String id, {
        String author = 'other',
        bool deleted = false,
      }) async {
        f.incoming.add(
          RoomRealtimeMessage(
            kind: RoomRealtimeMessageKind.chat,
            chatId: id,
            senderUserId: author,
            senderUsername: author,
            chatContent: 'message $id',
            chatVersion: deleted ? 2 : 1,
            chatEventKind: deleted
                ? RoomRealtimeChatEventKind.deleted
                : RoomRealtimeChatEventKind.created,
          ),
        );
        await step(t, 400);
      }

      await t.tap(toggle);
      await step(t);
      await arrive('one');
      await arrive('one');
      await arrive('two', author: 'viewer');
      await arrive('three');
      expect(f.chat.read, isEmpty);
      expect(find.widgetWithText(Badge, '2'), findsOneWidget);
      await arrive('three', deleted: true);
      expect(find.widgetWithText(Badge, '1'), findsOneWidget);
      await t.tap(toggle);
      await step(t, 400);
      expect(f.chat.read, ['two']);
      expect(t.widget<Badge>(find.byType(Badge)).isLabelVisible, isFalse);
      final tabs = find.byType(RoomCollaborationTabBar);
      final labels = t.widget<RoomCollaborationTabBar>(tabs).labels;
      await t.tap(find.descendant(of: tabs, matching: find.text(labels[1])));
      await step(t);
      await arrive('four');
      expect(f.chat.read, ['two']);
      await t.tap(find.descendant(of: tabs, matching: find.text(labels[0])));
      await step(t);
      expect(f.chat.read, ['two', 'four']);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      await arrive('five');
      expect(f.chat.read, ['two', 'four']);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await step(t);
      expect(f.chat.read, ['two', 'four', 'five']);
      await t.tap(toggle);
      // The panel is still mounted until the next frame. A message
      // delivered in this interval must not trigger a read receipt.
      await arrive('six');
      expect(f.chat.read, ['two', 'four', 'five']);
      await t.tap(toggle);
      await step(t, 400);
      expect(f.chat.read.last, 'six');
      if (kIsWeb) {
        t.widget<CustomVideoPlayer>(player).onToggleFullScreen!();
      } else {
        await t.tap(find.byKey(full));
      }
      await step(t, 400);
      await arrive('seven');
      expect(f.chat.read.last, 'six');
      await t.binding.handlePopRoute();
      await step(t, 450);
      expect(f.chat.read, ['two', 'four', 'five', 'six', 'seven']);
      await t.pumpWidget(const SizedBox.shrink());
      await step(t);
    },
  );

  for (final pending in [true, false]) {
    testWidgets('late P2P settings keep HTTP playback (pending: $pending)', (
      t,
    ) async {
      final f = _Room();
      await open(t, f);
      if (!pending) {
        f.video.ready();
        await step(t);
      }
      f.incoming.add(
        RoomRealtimeMessage(
          kind: RoomRealtimeMessageKind.roomSettings,
          resourceObserveId: 'room_settings',
          roomSettings: SyncTvRoomSettings(p2pMediaEnabled: false),
        ),
      );
      await step(t);
      expect(f.video.current, 1);
      expect(f.video.log, isNot(contains('dispose1')));
      if (pending) {
        f.video.ready();
        await step(t);
      }
      expect(player, findsOneWidget);
      f.status('two');
      await step(t);
      expect(f.video.current, 2);
      f.video.ready();
      await step(t);
      expect(f.commands, isEmpty);
      await t.pumpWidget(const SizedBox());
      await step(t, 21000);
    });
  }

  testWidgets('a dormant swarm offer cannot restart the HTTP player', (
    t,
  ) async {
    final f = _Room()..offerSwarm = true;
    await open(t, f);
    expect(f.p2p.enabled, isFalse);
    f.incoming.add(
      RoomRealtimeMessage(
        kind: RoomRealtimeMessageKind.roomSettings,
        roomSettings: SyncTvRoomSettings(p2pMediaEnabled: false),
      ),
    );
    await step(t);
    expect(f.video.current, 1);
    f.video.ready();
    await step(t);
    expect(player, findsOneWidget);
    expect(f.video.log, isNot(contains('dispose1')));
    await t.pumpWidget(const SizedBox());
    await step(t, 21000);
  });

  if (kIsWeb) {
    Future<_Room> startRendition(
      WidgetTester t, {
      bool free = true,
      bool ready = true,
    }) async {
      final f = _Room()
        ..signed = true
        ..free = free;
      await open(t, f);
      f.video.ready();
      await step(t);
      final original = t.widget<CustomVideoPlayer>(player);
      await original.controller.seekTo(const Duration(seconds: 79));
      await step(t);
      original.viewerQuality!.onSelected(ViewerQuality.adaptive);
      await step(t);
      expect(f.video.current, 2);
      expect(f.video.sources.last, contains('/adaptive.m3u8/'));
      if (ready) {
        f.video.ready();
        await step(t);
        final current = t.widget<CustomVideoPlayer>(player);
        if (free) expect(f.video.positions[2], const Duration(seconds: 79));
        await current.controller.seekTo(const Duration(seconds: 123));
        await step(t);
      }
      return f;
    }

    Future<void> settleFallback(WidgetTester t, _Room f) async {
      f.video.fail();
      await step(t, 3300);
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await step(t);
      expect(f.video.current, 3);
      expect(f.video.sources.last, f.video.sources.first);
    }

    for (final free in [true, false]) {
      testWidgets('rendition recovery after playback error, free=$free', (
        t,
      ) async {
        final f = await startRendition(t, free: free);
        await settleFallback(t, f);
        if (!free) f.status('one', time: 319, op: 'room');
        f.video.ready();
        await step(t);
        final position = f.video.positions[3];
        expect(f.commands, isEmpty);
        await t.pumpWidget(const SizedBox());
        await step(t, 21000);
        expect(position, Duration(seconds: free ? 123 : 319));
      });
    }

    for (final jump in [false, true]) {
      testWidgets('rendition recovery after failed original, jump=$jump', (
        t,
      ) async {
        final f = await startRendition(t, ready: false);
        await settleFallback(t, f);
        f.video.fail();
        await step(t);
        if (jump) {
          f.status('one', time: 319, op: 'newer');
          await step(t);
        }
        final retry = t.widget<PlaybackEmptyState>(empty).recoveryAction!;
        retry.onPressed();
        await step(t);
        expect(f.video.current, 4);
        expect(f.video.sources.last, contains('/smooth.m3u8/'));
        f.video.ready();
        await step(t);
        retry.onPressed();
        await step(t);
        expect(f.video.current, 4);
        final position = f.video.positions[4];
        expect(f.commands, isEmpty);
        await t.pumpWidget(const SizedBox());
        await step(t, 21000);
        expect(position, Duration(seconds: jump ? 319 : 79));
      });
    }

    testWidgets('rendition recovery cannot follow a previous episode', (
      t,
    ) async {
      final f = await startRendition(t);
      await settleFallback(t, f);
      final stale = t.widget<PlaybackEmptyState>(empty).loadingAction!;
      f.status('two', time: 301);
      await step(t, 3300);
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await step(t);
      expect(f.video.current, 4);
      stale.onPressed();
      f.video.ready();
      await step(t);
      expect(f.video.current, 4);
      expect(f.video.positions[4], const Duration(seconds: 301));
      expect(f.commands, isEmpty);
      await t.pumpWidget(const SizedBox());
      await step(t, 21000);
    });

    for (final disable in [false, true]) {
      testWidgets('rendition recovery manual override, disable free=$disable', (
        t,
      ) async {
        final f = await startRendition(t);
        final old = t.widget<CustomVideoPlayer>(player);
        await settleFallback(t, f);
        final action = t.widget<PlaybackEmptyState>(empty).loadingAction!;
        action.onPressed();
        await step(t);
        expect(f.video.current, 4);
        expect(f.video.sources.last, contains('/smooth.m3u8/'));
        expect(f.video.streams[3]!.hasListener, isFalse);
        if (disable) {
          old.onFreeModeChanged!(false);
          await step(t);
        }
        f.video.ready();
        await step(t);
        action.onPressed();
        old.viewerQuality!.onSelected(ViewerQuality.hd);
        await step(t);
        expect(f.video.current, 4);
        final selected = t.widget<CustomVideoPlayer>(player).viewerQuality!;
        expect(selected.selected, ViewerQuality.smooth);
        final position = f.video.positions[4];
        expect(f.commands, isEmpty);
        await t.pumpWidget(const SizedBox());
        await step(t, 21000);
        expect(
          position,
          disable
              ? const Duration(milliseconds: 45300)
              : const Duration(seconds: 123),
        );
      });
    }

    for (final replay in [false, true]) {
      testWidgets('rendition recovery during reconnect, replay=$replay', (
        t,
      ) async {
        final f = await startRendition(t);
        await settleFallback(t, f);
        f.disconnect();
        await step(t);
        f.reconnect();
        await step(t);
        if (replay) {
          f.status('one', replay: true);
        } else {
          f.status('one', time: 319, op: 'newer');
        }
        await step(t);
        f.video.ready();
        await step(t);
        expect(f.video.current, 3);
        final position = f.video.positions[3];
        expect(f.commands, isEmpty);
        await t.pumpWidget(const SizedBox());
        await step(t, 21000);
        expect(position, Duration(seconds: replay ? 123 : 319));
      });
    }

    testWidgets('rendition recovery forgets a seek on leaving free mode', (
      t,
    ) async {
      final f = await startRendition(t);
      final old = t.widget<CustomVideoPlayer>(player);
      old.viewerQuality!.onSelected(ViewerQuality.smooth);
      await step(t);
      old.onFreeModeChanged!(false);
      await step(t);
      old.onFreeModeChanged!(true);
      await step(t);
      f.video.ready();
      await step(t);
      expect(f.video.current, 3);
      final position = f.video.positions[3];
      expect(f.commands, isEmpty);
      await t.pumpWidget(const SizedBox());
      await step(t, 21000);
      expect(position, const Duration(milliseconds: 45300));
    });

    testWidgets('rendition recovery never retries a denied grant', (t) async {
      final f = await startRendition(t);
      f.video.streams[2]!.addError(
        PlatformException(code: 'hls_engine_error', message: 'http 403'),
      );
      await step(t);
      f.status('one', time: 300);
      await step(t);
      expect(f.video.current, 2);
      expect(t.widget<PlaybackEmptyState>(empty).recoveryAction, isNull);
      expect(f.commands, isEmpty);
      await t.pumpWidget(const SizedBox());
      await step(t, 21000);
    });

    testWidgets('a pending local switch can return to the free mode position', (
      t,
    ) async {
      final f = _Room()
        ..signed = true
        ..free = true;
      await open(t, f);
      f.video.ready();
      await step(t);
      final playing = t.widget<CustomVideoPlayer>(player);
      await playing.controller.seekTo(const Duration(seconds: 79));
      await step(t);
      playing.viewerQuality!.onSelected(ViewerQuality.smooth);
      await step(t, 7200);
      expect(f.video.current, 2);
      final stale = t.widget<PlaybackEmptyState>(empty).loadingAction!;
      await t.tap(find.text('切回原画'));
      await step(t, 3200);
      await t.runAsync(() => Future<void>.delayed(Duration.zero));
      await step(t);
      expect(f.video.current, 3);
      expect(f.video.sources.last, f.video.sources.first);
      stale.onPressed();
      f.video.ready();
      await step(t);
      expect(f.video.current, 3);
      expect(f.video.positions[3], const Duration(seconds: 79));
      expect(f.commands, isEmpty);
      await t.pumpWidget(const SizedBox());
      await step(t);
    });

    testWidgets('a slow signed opening can change quality locally once', (
      t,
    ) async {
      final f = _Room()..signed = true;
      await open(t, f);
      final button = find.byKey(const Key('playback_loading_quality'));
      expect(button, findsNothing);
      await step(t, 7100);
      expect(button.hitTestable(), findsOneWidget);
      expect(find.text('改用流畅 480p'), findsOneWidget);
      final first = t.widget<PlaybackEmptyState>(empty).loadingAction!;
      await t.tap(button);
      first.onPressed();
      await step(t);
      expect(f.video.current, 2);
      expect(f.video.streams[1]!.hasListener, isFalse);
      expect(f.video.sources.last, contains('/smooth.m3u8/'));
      expect(button, findsNothing);
      await step(t, 7100);
      expect(find.text('切回原画'), findsOneWidget);
      final second = t.widget<PlaybackEmptyState>(empty).loadingAction!;
      f.video.ready();
      await step(t);
      second.onPressed();
      await step(t);
      expect(f.video.current, 2);
      expect(f.video.positions[2], const Duration(milliseconds: 45300));
      expect(f.commands, isEmpty);
      await t.pumpWidget(const SizedBox());
      await step(t);
    });
  }

  testWidgets('switching or leaving cancels the opening deadline immediately', (
    t,
  ) async {
    final f = _Room();
    await open(t, f);
    f.status('two');
    await step(t);
    expect(f.video.current, 2);
    expect(f.video.streams[1]!.hasListener, isFalse);
    await t.runAsync(() => Future<void>.delayed(Duration.zero));
    await step(t);
    expect(f.video.log, contains('dispose1'));
    await t.pumpWidget(const SizedBox());
    await step(t);
    expect(f.video.streams[2]!.hasListener, isFalse);
    await t.runAsync(() => Future<void>.delayed(Duration.zero));
    await step(t);
    expect(f.video.log, contains('dispose2'));
    expect(f.commands, isEmpty);
    // Neither 20-second initialization deadline may survive disposal.
    expect(t.binding.hasScheduledFrame, isFalse);
  });

  for (final surface in ['room', 'fullscreen', 'compact', 'chat', 'partial']) {
    testWidgets('video failure notice in $surface', (t) async {
      final f = _Room()..compact = surface == 'compact';
      await open(t, f);
      if (surface == 'fullscreen') {
        f.video.ready();
        await step(t);
        t.widget<CustomVideoPlayer>(player).onToggleFullScreen!();
        await step(t, 650);
        f.status('two');
        await step(t);
      } else if (surface == 'compact') {
        f.active.value = true;
        await step(t);
      } else if (surface == 'chat') {
        await t.tap(find.byIcon(Icons.keyboard_arrow_down_rounded));
        await step(t, 540);
      }
      f.video.fail();
      await step(t, 400);
      final message = t.widget<PlaybackEmptyState>(empty).error!;
      void singleNotice() {
        final notices = find.semantics.byLabel(message).evaluate();
        expect(notices, hasLength(1));
        expect(notices.single.flagsCollection.isLiveRegion, isTrue);
        expect(notices.single.flagsCollection.isHidden, isFalse);
      }

      singleNotice();
      if (surface == 'partial') {
        final scroll = Scrollable.of(t.element(empty)).position;
        final top = t.getRect(empty).top;
        scroll.jumpTo(t.getRect(find.text(message)).bottom - top + 2);
        await step(t);
        expect(t.getRect(empty).bottom, greaterThan(top));
        final retry = find.byKey(const Key('playback_retry_source'));
        expect(retry.hitTestable(), findsOneWidget);
        expect(t.getSemantics(retry).flagsCollection.isHidden, isFalse);
        singleNotice();
        scroll.jumpTo(0);
        await step(t);
        singleNotice();
      }
      if (surface == 'chat') {
        await t.tap(find.byIcon(Icons.keyboard_arrow_up_rounded));
        await step(t, 530);
        singleNotice();
      }
      expect(find.text(message), findsOneWidget);
      await step(t, 3250);
      expect(find.text(message), findsOneWidget);
      singleNotice();
      expect(f.commands, isEmpty);
      await t.pumpWidget(const SizedBox());
      await step(t);
    });
  }

  for (final scenario in ['retry', 'escape', 'back', 'next']) {
    testWidgets('fullscreen episode change supports $scenario', (t) async {
      final f = _Room();
      await open(t, f);
      f.video.ready();
      await step(t);
      if (kIsWeb) {
        // The browser button requests DOM fullscreen outside this widget test.
        t.widget<CustomVideoPlayer>(player).onToggleFullScreen!();
      } else {
        await t.tap(find.byKey(full));
      }
      await step(t, 600);
      expect(t.widget<CustomVideoPlayer>(player).isFullScreen, isTrue);
      f.status('two');
      await step(t);
      await step(t, 6200);
      expect(t.widget<PlaybackEmptyState>(empty).loading, isTrue);
      expect(exit.hitTestable(), findsOneWidget);
      expect(t.getRect(exit).left, greaterThanOrEqualTo(42));
      expect(t.getRect(exit).width, greaterThanOrEqualTo(44));
      final staysFull = scenario == 'retry' || scenario == 'next';
      switch (scenario) {
        case 'retry':
          f.video.fail();
          await step(t);
          await step(t, 6300);
          final state = t.widget<PlaybackEmptyState>(empty);
          expect(state.error, isNotNull);
          expect(state.loading, isFalse);
          await t.tap(find.text('重新加载播放源'));
        case 'next':
          f.status('three');
        case 'escape':
          await t.sendKeyEvent(LogicalKeyboardKey.escape);
        case 'back':
          await t.tap(exit);
      }
      await step(t, 620);
      await step(t, 620);
      expect(f.video.current, staysFull ? 3 : 2);
      f.video.ready();
      await step(t);
      expect(t.widget<CustomVideoPlayer>(player).isFullScreen, staysFull);
      expect(f.commands, isEmpty);
      if (scenario == 'retry') {
        // This action shows a one-second confirmation toast.
        await step(t, 1200);
        await step(t, 300);
      }
      await t.pumpWidget(const SizedBox());
      await step(t);
    });
  }

  for (final scenario in [
    'load',
    'pause',
    'offline',
    'continue',
    'free',
    'pip',
  ]) {
    testWidgets('system background and resume with $scenario', (t) async {
      final f = _Room()..free = scenario == 'free';
      f.active.value = scenario == 'pip';
      await open(t, f, play: true);
      bool playing() =>
          t.widget<CustomVideoPlayer>(player).controller.value.isPlaying;
      void resume() {
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }

      if (scenario != 'load') {
        f.video.ready();
        await step(t);
        expect(playing(), isTrue);
      }
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      try {
        if (scenario == 'load') f.video.ready();
        if (scenario == 'offline') f.disconnect();
        await step(t);
        if (scenario == 'load' || scenario == 'pause') {
          f.status('one', time: 59.8);
        }
        if (scenario == 'continue') f.status('one', time: 59.8, play: true);
        await step(t, 2300);
        if (!f.free && !f.active.value) expect(playing(), isFalse);
        if (scenario == 'load') expect(f.video.log, isNot(contains('play1')));
        f.video.log.clear();
      } finally {
        resume();
      }
      await step(t);
      final shouldPlay = scenario == 'continue' || f.free || f.active.value;
      expect(playing(), shouldPlay);
      if (scenario == 'offline') {
        f.reconnect();
        await step(t);
        expect(playing(), isFalse);
        f.status('one', time: 59.8);
        await step(t);
        expect(playing(), isFalse);
        expect(f.video.positions[1], const Duration(milliseconds: 59800));
      }
      if (!shouldPlay) expect(f.video.log, isNot(contains('play1')));
      expect(f.commands, isEmpty);
      await t.pumpWidget(const SizedBox());
      await step(t, 21000);
    });
  }
}

// Exercise the complete room widget with local events and no network access.
final class _MemoryPlayerVolumeStore implements PlayerVolumePreferencesStore {
  PlayerVolumePreferenceValues values = const PlayerVolumePreferenceValues();

  @override
  Future<PlayerVolumePreferenceValues> load() async => values;

  @override
  Future<void> save(PlayerVolumePreferenceValues values) async {
    this.values = values;
  }
}

PlayerVolumePreferencesController _volumePreferences() =>
    PlayerVolumePreferencesController(store: _MemoryPlayerVolumeStore());

final class _MemoryP2pPreferencesStore implements P2pMediaPreferencesStore {
  P2pMediaPreferenceValues value = const P2pMediaPreferenceValues();

  @override
  Future<P2pMediaPreferenceValues> load() async => value;

  @override
  Future<void> save(P2pMediaPreferenceValues values) async {
    value = values;
  }
}

final class _MemoryOverlayPreferencesStore
    implements PlaybackOverlayPreferencesStore {
  PlaybackOverlayPreferenceValues value =
      const PlaybackOverlayPreferenceValues();

  @override
  Future<PlaybackOverlayPreferenceValues> load() async => value;

  @override
  Future<void> save(PlaybackOverlayPreferenceValues values) async {
    value = values;
  }
}

P2pMediaPreferencesController _p2pPreferences() =>
    P2pMediaPreferencesController(store: _MemoryP2pPreferencesStore());

PlaybackOverlayPreferencesController _overlayPreferences() =>
    PlaybackOverlayPreferencesController(
      store: _MemoryOverlayPreferencesStore(),
    );

class _Room
    implements
        RoomRealtimeEngineFactory,
        RoomRealtimeEngine,
        RoomSessionGateway,
        RoomRealtimeProtocol,
        PictureInPictureController,
        ResourceUrlResolver,
        P2pMediaRuntimeFactory,
        P2pMediaSession {
  final p2p = _p2pPreferences();
  @override
  final ValueNotifier<bool> active = ValueNotifier(false);
  final incoming = StreamController<RoomRealtimeMessage>.broadcast();
  final changes = StreamController<RoomRealtimeLifecycle>.broadcast();
  final commands = <List<int>>[];
  final video = _VideoPlatform();
  final chat = _Chat();
  bool withChat = false;
  int version = 0;
  bool free = false;
  bool offerSwarm = false;
  bool signed = false;
  @override
  int get uploadedBytes => 0;
  @override
  Set<String> get activeSwarms => {};
  @override
  int get connectedPeerCount => 0;
  @override
  bool get available => false;
  @override
  bool get supportsWindowDragging => false;
  @override
  bool get usesCompactApplicationSurface => compact;
  bool compact = false;
  @override
  bool get isConnected => true;
  bool sharedUrl = false;
  void revoke() => incoming.add(
    const RoomRealtimeMessage(
      kind: RoomRealtimeMessageKind.myStatus,
      selfMember: AdminRoomMember(
        roomId: 'fixture',
        userId: 'viewer',
        username: 'viewer',
        role: common.RoomMemberRole.ROOM_MEMBER_ROLE_MEMBER,
        permissions: 0,
        addedPermissions: 0,
        removedPermissions: 0,
        adminAddedPermissions: 0,
        adminRemovedPermissions: 0,
        joinedAt: 0,
        isOnline: true,
      ),
    ),
  );
  void status(
    String episode, {
    bool play = false,
    double time = 45.3,
    String targetHash = '',
    bool replay = false,
    String op = '',
    String mode = '',
  }) {
    final url = signed
        ? '${Uri.base.origin}/api/playback-providers/room_x/alist/$episode/files/direct/0'
              '?sig=fixture&uid=viewer&exp=4102444800'
        : 'https://video.test/$episode.mp4';
    final entry = RoomMediaEntry(
      id: episode,
      name: 'Episode $episode',
      url: sharedUrl ? 'https://video.test/shared.mp4' : url,
      type: 'mp4',
      selectedPlaybackMode: offerSwarm ? 'direct' : mode,
      playbackModes: [
        if (offerSwarm)
          SyncTvPlaybackModeOption(
            key: 'direct',
            urls: [
              SyncTvPlaybackUrlOption(
                url: url,
                name: 'original',
                p2pDelivery: const P2pResourceDelivery(
                  swarmId: 'fixture',
                  swarmTicket: 'offer',
                ),
              ),
            ],
          ),
      ],
    );
    final next = SyncTvPlaybackStatus(
      entry: entry,
      playingMediaId: episode,
      targetHash: targetHash,
      version: replay ? version : ++version,
      clientOperationId: op,
      generatedAtMillis: DateTime.now().millisecondsSinceEpoch,
      isPlaying: play,
      currentTime: time,
    );
    incoming.add(
      RoomRealtimeMessage(
        kind: RoomRealtimeMessageKind.status,
        playbackStatus: next,
      ),
    );
  }

  void disconnect() =>
      changes.add(const RoomRealtimeDisconnected(retryPlanned: true));
  void reconnect() => changes.add(const RoomRealtimeConnected());
  @override
  Future<void> syncServerTime({bool refresh = false}) async {}
  @override
  String get serverBaseUrl => 'https://room.test';
  @override
  SyncTvSessionIdentity get sessionIdentity => withChat
      ? const AccountSessionIdentity()
      : const AnonymousSessionIdentity();
  @override
  Stream<void> get authErrors => const Stream.empty();
  @override
  String resolve(String url) => url;
  @override
  bool isServerResource(String url) =>
      signed && url.startsWith('${Uri.base.origin}/api/playback-providers/');
  @override
  Map<String, String> get authenticatedHeaders => {};
  @override
  Stream<RoomRealtimeMessage> get messages => incoming.stream;
  @override
  Stream<RoomRealtimeLifecycle> get lifecycle => changes.stream;
  @override
  bool send(List<int> bytes) {
    commands.add(bytes);
    return true;
  }

  @override
  void start() {}
  @override
  Future<void> close() async {
    await incoming.close();
    await changes.close();
  }

  @override
  Future<void> dispose() async {}
  @override
  Future<bool> initialize() async => false;
  @override
  Future<void> exit({bool restoreDesktopBounds = true}) async {}
  @override
  List<List<int>> encodeInitialObservations({
    bool includeResolvedPlayback = true,
  }) => [];
  @override
  Future<void> resetSignalingSession() async {}
  @override
  Future<void> setActiveSwarms(Map<String, String> swarms) async {}
  @override
  dynamic noSuchMethod(Invocation i) {
    if ([#create, #createSession].contains(i.memberName)) return this;
    throw UnimplementedError('${i.memberName}');
  }

  Future<Widget> app() async {
    platform.VideoPlayerPlatform.instance = video;
    final fake = _VoiceAndCaptions();
    final mode = PlaybackModePreferencesController(store: _Mode());
    if (free) {
      await mode.update(const PlaybackModeConfig(freeModeEnabled: true));
    }
    await p2p.load();
    return DependencyRegistryScope(
      values: {
        RoomChatGateway: chat,
        AccountGateway: _Account(),
        RoomPlaybackGateway: _Playback(),
        RoomManagementGateway: _Manager(withChat),
        MediaLibraryGateway: _Library(),
        RoomSessionGateway: this,
        RoomRealtimeProtocol: sharedUrl
            ? const ProtobufRoomRealtimeProtocol()
            : this,
        RoomRealtimeEngineFactory: this,
        ResourceUrlResolver: this,
        PictureInPictureController: this,
        ServerConnectionGateway: _Server(),
        P2pMediaRuntimeFactory: this,
        PlayerVolumePreferencesController: _volumePreferences(),
        VoiceChatSessionFactory: fake,
        SubtitleSource: fake,
        DanmakuSource: fake,
        PlaybackModePreferencesController: mode,
        PlaybackOverlayPreferencesController: _overlayPreferences(),
        RealtimeEventLogPreferencesController:
            RealtimeEventLogPreferencesController(store: _Log()),
      },
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        locale: const Locale('zh'),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: AppTheme.dark,
        home: RoomScreen(
          room: SyncTvRoom(
            creatorId: 'test',
            roomId: 'fixture',
            roomName: 'Screening',
            myPermissions: withChat
                ? RoomEffectivePermissions.viewChatHistory |
                      (sharedUrl
                          ? RoomEffectivePermissions.controlPlaybackState
                          : 0) |
                      RoomEffectivePermissions.browseLibrary
                : 0,
            onlineMemberCount: 3,
          ),
          p2pMediaPreferences: p2p,
        ),
      ),
    );
  }
}

class _Empty {
  @override
  dynamic noSuchMethod(Invocation i) =>
      throw UnimplementedError('${i.memberName}');
}

class _Chat extends _Empty implements RoomChatGateway {
  final read = <String>[];

  @override
  Future<List<RoomChatMessageInfo>> getPlaybackMessages(
    String roomId, {
    String playbackMediaId = '',
    String playbackPlaylistId = '',
    List<int> playbackTarget = const [],
    double positionSeconds = 0,
    double beforeSeconds = 30,
    double afterSeconds = 30,
    int limit = 50,
    bool includeDeleted = false,
    List<pb.ChatMessageType> includeMessageTypes = const [],
  }) async => const [];

  @override
  Future<ChatReadStateInfo> markRead(String roomId, String messageId) async {
    read.add(messageId);
    return ChatReadStateInfo(
      roomId: roomId,
      userId: 'viewer',
      lastReadMessageId: messageId,
      lastReadEventId: '',
      lastReadEventSequence: 1,
      updatedAt: 1,
      unreadCount: 0,
    );
  }
}

class _Account extends _Empty implements AccountGateway {
  @override
  Future<BlockedUsersPage> listBlockedUsers({
    int page = 1,
    int pageSize = 50,
    String? search,
  }) async => const BlockedUsersPage(users: [], total: 0);
}

class _Manager extends _Empty implements RoomManagementGateway {
  _Manager(this.withChat);
  final bool withChat;
  @override
  Future<SyncTvUser> getMe({bool refresh = false}) async {
    if (!withChat) throw UnimplementedError();
    return SyncTvUser(
      id: 'viewer',
      username: 'viewer',
      role: AccountUserRole(common.UserRole.USER_ROLE_USER),
    );
  }
}

class _Library extends _Empty implements MediaLibraryGateway {}

class _Server extends _Empty implements ServerConnectionGateway {
  @override
  Future<ServerInfo> getServerInfo({bool refresh = false}) async =>
      const ServerInfo(serverId: 'fixture', serverName: 'Test');
}

class _Playback extends _Empty implements RoomPlaybackGateway {}

class _Mode extends _Empty implements PlaybackModePreferencesStore {
  @override
  Future<PlaybackModeConfig> load() async => PlaybackModeConfig.defaults;
  @override
  Future<void> save(PlaybackModeConfig config) async {}
}

class _Log extends _Empty implements RealtimeEventLogPreferencesStore {}

class _VoiceAndCaptions
    implements
        VoiceChatSessionFactory,
        VoiceChatSession,
        DanmakuSource,
        SubtitleSource {
  @override
  dynamic noSuchMethod(Invocation i) {
    if (i.memberName == #create) return this;
    if (i.memberName == #dispose) return Future<void>.value();
    if ([#isConnected, #isMuted, #hasPeersConnected].contains(i.memberName)) {
      return false;
    }
    throw UnimplementedError('${i.memberName}');
  }
}

class _VideoPlatform extends platform.VideoPlayerPlatform {
  final attempts = <Duration>[];
  Completer<void>? _gate;
  Completer<void> holdNextSeek() => _gate = Completer<void>();
  final sources = <String>[];
  final streams = <int, StreamController<platform.VideoEvent>>{};
  final positions = <int, Duration>{};
  final log = <String>[];
  int current = 0;
  @override
  Future<void> init() async {}
  @override
  Future<int?> createWithOptions(platform.VideoCreationOptions options) async {
    sources.add(options.dataSource.uri ?? '');
    final id = ++current;
    streams[id] = StreamController<platform.VideoEvent>();
    positions[id] = Duration.zero;
    log.add('open$id');
    return id;
  }

  void ready({int? id}) => streams[id ?? current]!.add(
    platform.VideoEvent(
      eventType: platform.VideoEventType.initialized,
      duration: const Duration(minutes: 30),
      size: const Size(1280, 720),
    ),
  );
  void fail({int? id}) => streams[id ?? current]!.addError(
    PlatformException(code: 'VideoError', message: 'network error'),
  );
  @override
  Stream<platform.VideoEvent> videoEventsFor(int id) => streams[id]!.stream;
  @override
  Future<void> dispose(int id) async {
    log.add('dispose$id');
    await streams[id]!.close();
  }

  @override
  Future<void> setLooping(int id, bool value) async {}
  @override
  Future<void> setVolume(int id, double value) async {}
  @override
  Future<void> setPlaybackSpeed(int id, double value) async {}
  @override
  Future<void> pause(int id) async {
    log.add('pause$id');
  }

  @override
  Future<void> play(int id) async {
    log.add('play$id');
  }

  @override
  Future<void> seekTo(int id, Duration value) async {
    attempts.add(value);
    final gate = _gate;
    _gate = null;
    if (gate != null) await gate.future;
    positions[id] = value;
    log.add('seek$id:${value.inMilliseconds}');
  }

  @override
  Future<Duration> getPosition(int id) async => positions[id]!;
  @override
  Widget buildViewWithOptions(platform.VideoViewOptions options) =>
      const ColoredBox(color: Color(0xff223348));
}
