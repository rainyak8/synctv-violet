import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/contracts/room_management_models.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/features/home/application/spotlight_session.dart';
import 'package:synctv_app/features/home/presentation/widgets/room_spotlight.dart';
import 'package:synctv_app/l10n/l10n.dart';

const _scene = ValueKey('scene');
const room = 'room_1';
const _frameInterval = Duration(milliseconds: 16);

class _PreviewAccount {
  _PreviewAccount(this.user, this.generation, this.title, this.color);
  final String user, title;
  final Color color;
  final int generation;
  bool current = true, allowed = true;
  int reads = 0, subscriptions = 0;
  Future<bool>? access, visibility;
  final events = StreamController<PlaybackNotice>.broadcast(sync: true);
  final frames = <ui.Image>[];
  late final session = SpotlightSession(
    generation: generation,
    userId: user,
    server: Uri.parse('https://example.test'),
    memberOnly: true,
    isCurrent: () => current,
    checkAccess: (_) => access ?? Future.value(allowed),
    checkMemberVisibility: (_) => visibility ?? Future.value(allowed),
    watchState: (_) {
      subscriptions++;
      return events.stream;
    },
    watchPlayback: (_) => throw StateError('no video request'),
    getMedia: (_, _) => throw StateError('no media request'),
    stoppedStill: (_, cursor) {
      reads++;
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(color, BlendMode.src);
      final picture = recorder.endRecording();
      final image = picture.toImageSync(48, 24);
      picture.dispose();
      frames.add(image);
      return Stream.value((
        frame: (image: image, frameId: 'a' * 32),
        title: '$title.mkv',
      ));
    },
    checkStoppedStill: (_, _, _) async =>
        allowed ? StillAccess.current : StillAccess.denied,
  );
  Widget build() => MaterialApp(
    localizationsDelegates: AppLocalizations.localizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(
      body: Center(
        child: RepaintBoundary(
          key: _scene,
          child: ColoredBox(
            color: Colors.black,
            child: RoomSpotlightGroup(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final i in [0, 1])
                    KeyedSubtree(
                      key: ValueKey(i),
                      child: RoomSpotlight(
                        key: ValueKey((
                          session.server,
                          session.generation,
                          session.userId,
                          room,
                          'member',
                        )),
                        roomId: room,
                        session: session,
                        builder: (art, media) => SizedBox(
                          width: 180,
                          height: 30,
                          child: Row(
                            children: [
                              SizedBox(
                                width: 48,
                                height: 24,
                                child: art == null
                                    ? null
                                    : RawImage(image: art.image),
                              ),
                              if (media != null) Text(media.title),
                            ],
                          ),
                        ),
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
  void emit([int i = 1]) => events.add(
    RoomResourceChanged<SyncTvPlaybackStatus>(
      version: '$i',
      snapshot: SyncTvPlaybackStatus(historyCursorId: 'ph_$i', version: i),
    ),
  );
  Future<void> play(WidgetTester t) async {
    emit();
    await t.pump(const Duration(milliseconds: 190));
    await t.pump();
    expect(reads, 1);
    expect(subscriptions, 1);
    expect(find.byType(RawImage), findsNWidgets(2));
    expect(find.text(title), findsNWidgets(2));
    await _expectBothColors(t, color);
  }
}

Future<void> _expectBothColors(WidgetTester t, Color expected) async {
  final boundary = t.renderObject<RenderRepaintBoundary>(find.byKey(_scene));
  final pixels = boundary.toImageSync();
  final data = await t.runAsync(
    () => pixels.toByteData(format: ui.ImageByteFormat.rawRgba),
  );
  for (final y in [15, 45]) {
    final index = (y * pixels.width + 24) * 4;
    final actual = Color.fromARGB(
      data!.getUint8(index + 3),
      data.getUint8(index),
      data.getUint8(index + 1),
      data.getUint8(index + 2),
    );
    expect(actual, expected);
  }
  pixels.dispose();
}

Future<void> _expectBothHidden(WidgetTester t) async {
  await t.pump(_frameInterval);
  expect(find.byType(RawImage), findsNothing);
  expect(find.text('Copper'), findsNothing);
  await _expectBothColors(t, Colors.black);
}

void main() {
  late _PreviewAccount old, next;
  setUp(() {
    old = _PreviewAccount('usr_1', 1, 'Copper', const Color(0xffff0000));
    next = _PreviewAccount('usr_2', 2, 'Jade', const Color(0xff00ff00));
  });
  tearDown(() async {
    await old.events.close();
    await next.events.close();
  });
  testWidgets(
    'displayed private duplicate views both go dark on access event',
    (t) async {
      await t.pumpWidget(old.build());
      await old.play(t);
      old.allowed = false;
      old.events.add(
        const RoomResourceWatchFailed<SyncTvPlaybackStatus>(
          code: 403,
          message: '',
        ),
      );
      expect(old.frames.single.debugDisposed, isTrue);
      await _expectBothHidden(t);
      expect(old.events.hasListener, isFalse);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'silent membership removal is handled on first foreground check',
    (t) async {
      await t.pumpWidget(old.build());
      await old.play(t);
      old.allowed = false;
      await t.pump(const Duration(seconds: 15));
      await _expectBothHidden(t);
      expect(old.reads, 1);
      expect(old.events.hasListener, isFalse);
      expect(old.frames.single.debugDisposed, isTrue);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'same room replacement account has no prior pixels in its first frame',
    (t) async {
      await t.pumpWidget(old.build());
      await old.play(t);
      final gate = Completer<bool>();
      next.access = gate.future;
      old.current = false;
      await t.pumpWidget(next.build());
      await _expectBothColors(t, Colors.black);
      expect(find.text('Copper'), findsNothing);
      expect(old.frames.single.debugDisposed, isTrue);
      expect(old.events.hasListener, isFalse);
      old.emit(2);
      await _expectBothHidden(t);
      gate.complete(true);
      await t.pump();
      await next.play(t);
      expect(find.text('Copper'), findsNothing);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'ten immediate background cycles never repaint the stale private frame',
    (t) async {
      await t.pumpWidget(old.build());
      await old.play(t);
      final gate = Completer<bool>();
      old.access = gate.future;
      for (var i = 0; i < 10; i++) {
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      }
      expect(old.frames.single.debugDisposed, isTrue);
      await _expectBothHidden(t);
      gate.complete(false);
      await _expectBothHidden(t);
      expect(old.events.hasListener, isFalse);
      expect(old.reads, 1);
      await t.pumpWidget(const SizedBox());
    },
  );
  testWidgets(
    'pending prior authorization never reappears after resume or account change',
    (t) async {
      await t.pumpWidget(old.build());
      await old.play(t);
      final stale = Completer<bool>();
      old.visibility = stale.future;
      old.emit(2);
      await t.pump(const Duration(milliseconds: 210));
      await _expectBothHidden(t);
      expect(old.frames.length, 2);
      expect(old.frames.last.debugDisposed, isFalse);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      old.current = false;
      await t.pumpWidget(next.build());
      await _expectBothHidden(t);
      expect(old.frames.last.debugDisposed, isTrue);
      await next.play(t);
      stale.complete(true);
      await t.pump(_frameInterval);
      await _expectBothColors(t, next.color);
      expect(find.text('Copper'), findsNothing);
      expect(find.text('Jade'), findsNWidgets(2));
      await t.pumpWidget(const SizedBox());
    },
  );
}
