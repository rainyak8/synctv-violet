import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/contracts/account_models.dart';
import 'package:synctv_app/core/presentation/widgets/cinema_backdrop.dart';
import 'package:synctv_app/contracts/room_management_models.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/features/home/application/spotlight_session.dart';
import 'package:synctv_app/features/home/infrastructure/spotlight_poster.dart';
import 'package:synctv_app/features/home/presentation/home_view.dart';
import 'package:synctv_app/features/home/showcase/home_showcase.dart';
import 'package:synctv_app/src/generated/proto/client.pbenum.dart';
import 'package:synctv_app/src/generated/proto/common.pbenum.dart';
import 'package:synctv_app/src/generated/proto/source_config.pbenum.dart';

const _room = 'room_A';
const _available = ResourceAvailability.RESOURCE_AVAILABILITY_AVAILABLE;
const _provider = SourceProvider.SOURCE_PROVIDER_SYNOLOGY;
const _poster =
    '/api/providers/synology/image?kind=poster&serverId=s&itemId=12&mediaType=movie';
const _video =
    '/api/playback-providers/room_A/synology/v1/file-streams/direct/0?sig=s&uid=test&exp=4102444800';
const _art = {
  'synology': {'posterUrl': _poster},
};
const _settle = Duration(milliseconds: 220);

PlaybackNotice _event(
  String id, {
  bool playing = true,
  String cursor = '',
  double position = 0,
  bool resolved = false,
  bool art = false,
  String room = _room,
  SourceProvider provider = _provider,
  String video = _video,
}) => RoomResourceChanged(
  version: '1',
  snapshot: SyncTvPlaybackStatus(
    isPlaying: playing,
    historyCursorId: cursor,
    currentTime: position,
    targetHash:
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
    playingMediaId: id,
    entry: RoomPlaybackEntry(
      id: id,
      roomId: room,
      name: '',
      type: 'mp4',
      url: resolved ? video : '',
      sourceProvider: provider,
      metadata: art ? {'playbackMetadata': _art} : const {},
    ),
  ),
);

RoomMediaItem _item(
  String id, {
  bool poster = true,
  SourceProvider provider = _provider,
  int version = 0,
}) => RoomMediaItem(
  id: id,
  version: version,
  name: '',
  url: '',
  roomId: _room,
  sourceProvider: provider,
  availability: _available,
  metadata: poster ? {'provider': _art} : const {},
);

ui.Image _image() {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder);
  final picture = recorder.endRecording();
  final image = picture.toImageSync(6, 4);
  picture.dispose();
  return image;
}

class _Preview {
  _Preview([this.generation = 1]);
  final int generation;
  final events = StreamController<PlaybackNotice>.broadcast(sync: true);
  bool current = true;
  bool allowed = true;
  bool visible = true;
  int visibilityChecks = 0;
  int accessChecks = 0;
  Future<bool>? gate;
  Future<bool>? visibilityGate;
  final stillChecks = <(String, String, String)>[];
  int mediaReads = 0;
  int playbackReads = 0;
  int serverReads = 0;
  int videoReads = 0;
  Future<RoomMediaItem> Function(String) media = (id) async => _item(id);
  Stream<PlaybackNotice> Function() playback = () =>
      Stream.value(_event('med_A', resolved: true));
  Stream<ui.Image> Function() video = () => Stream.value(_image());
  Stream<SpotlightFrame> Function() frame = () =>
      Stream.value((image: _image(), frameId: 'a' * 32));

  late final session = SpotlightSession(
    generation: generation,
    userId: 'showcase-user',
    server: Uri.parse('https://example.test'),
    isCurrent: () => current,
    checkAccess: (_) {
      accessChecks++;
      return gate ?? Future.value(allowed);
    },
    checkPublicVisibility: (id) async {
      visibilityChecks++;
      return visibilityGate ?? Future.value(visible);
    },
    watchState: (_) => events.stream,
    getMedia: (_, id) {
      mediaReads++;
      return media(id);
    },
    watchPlayback: (_) {
      playbackReads++;
      return playback();
    },
    alistStill: (_, _) {
      serverReads++;
      return frame();
    },
    checkAlistStill: (room, id, hash, frameId) async {
      stillChecks.add((room, id, hash));
      return StillAccess.denied;
    },
    still: (uri, seconds) {
      videoReads++;
      return video();
    },
  );

  Widget home({bool private = false, bool signedIn = true}) {
    final room = SyncTvRoom(
      roomId: _room,
      roomName: 'Room',
      creatorId: 'owner',
      joined: true,
      isPublic: !private,
      hasExplicitVisibility: true,
      status: RoomStatus.ROOM_STATUS_ACTIVE,
      availability: _available,
      discoveryAccess: RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_ENTER,
      myPermissions: RoomEffectivePermissions.browseLibrary,
    );
    return HomeShowcaseApp(
      state: HomeViewState(
        identity: signedIn
            ? const AccountSessionIdentity()
            : const AnonymousSessionIdentity(),
        hasServer: true,
        isLoading: false,
        isLoadingTaxonomy: false,
        rooms: [room],
        featuredRooms: [],
        joinedRooms: [room],
        categories: [],
        totalRooms: 1,
        page: 1,
        pageCount: 1,
        selectedCategoryId: '',
        selectedLabelCount: 0,
        favoriteRoomIdsInFlight: {},
        currentUser: homeShowcaseState().currentUser,
        spotlightSession: session,
      ),
    );
  }
}

void main() {
  late _Preview preview;
  setUp(() => preview = _Preview());
  tearDown(() => preview.events.close());

  testWidgets('public watch waits for access and rechecks on return', (
    tester,
  ) async {
    final gate = Completer<bool>();
    preview.gate = gate.future;
    await tester.pumpWidget(preview.home());
    expect(preview.events.hasListener, isFalse);
    gate.complete(true);
    await tester.pump();
    expect(preview.events.hasListener, isTrue);
    preview.events.add(_event('med_A'));
    await tester.pump(_settle);
    await tester.pump();
    final previous = tester.widget<RawImage>(find.byType(RawImage)).image!;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(preview.events.hasListener, isFalse);
    expect(previous.debugDisposed, isTrue);
    final recheck = Completer<bool>();
    preview.gate = recheck.future;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(find.byType(RawImage), findsNothing);
    expect(preview.events.hasListener, isFalse);
    recheck.complete(false);
    await tester.pump();
    await tester.pump(const Duration(seconds: 44));
    expect(find.byType(RawImage), findsNothing);
    expect(preview.videoReads, 1);
    await tester.pump(const Duration(minutes: 6));
    expect(preview.events.hasListener, isFalse);
    expect(preview.accessChecks, 2);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('access timeout backs off before a fresh authorization', (
    tester,
  ) async {
    preview.gate = Completer<bool>().future;
    await tester.pumpWidget(preview.home());
    await tester.pump(const Duration(seconds: 8));
    preview.gate = null;
    await tester.pump(const Duration(seconds: 9));
    expect(preview.events.hasListener, isFalse);
    await tester.pump(const Duration(seconds: 1));
    expect(preview.accessChecks, 2);
    expect(preview.events.hasListener, isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'a public card turning private during video decode never paints',
    (tester) async {
      final pending = Completer<ui.Image>();
      preview.video = () => Stream.fromFuture(pending.future);
      await tester.pumpWidget(preview.home());
      preview.events.add(_event('med_A'));
      await tester.pump(_settle);
      expect(preview.videoReads, 1);
      preview.visible = false;
      final pixels = _image();
      pending.complete(pixels);
      await tester.pumpAndSettle();
      expect(preview.events.hasListener, isFalse);
      expect(pixels.debugDisposed, isTrue);
      expect(find.byType(RawImage), findsNothing);
      expect(preview.videoReads, 1);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'foreground privacy change drops the frame on the light recheck',
    (tester) async {
      await tester.pumpWidget(preview.home());
      await tester.pump(const Duration(seconds: 15));
      expect(preview.visibilityChecks, 0, reason: 'no image yet');
      preview.events.add(_event('med_A'));
      await tester.pump(_settle);
      await tester.pump();
      final previous = tester.widget<RawImage>(find.byType(RawImage)).image!;
      expect(preview.visibilityChecks, 1);
      preview.visible = false;
      await tester.pump(const Duration(seconds: 15));
      await tester.pump();
      expect(previous.debugDisposed, isTrue);
      expect(preview.events.hasListener, isFalse);
      expect(preview.accessChecks, 1);
      expect(preview.visibilityChecks, 2);
      expect(preview.mediaReads, 1);
      expect(find.byType(RawImage), findsNothing);
    },
  );

  testWidgets(
    'a slow multi-step permission check expires before the next tick',
    (tester) async {
      await tester.pumpWidget(preview.home());
      preview.events.add(_event('med_A'));
      await tester.pump(_settle);
      await tester.pump();
      final previous = tester.widget<RawImage>(find.byType(RawImage)).image!;
      final visible = Completer<bool>();
      final media = Completer<RoomMediaItem>();
      preview.visibilityGate = visible.future;
      preview.media = (_) => media.future;
      await tester.pump(const Duration(seconds: 15) - _settle);
      expect(preview.visibilityChecks, 2);
      await tester.pump(const Duration(seconds: 7));
      visible.complete(true);
      await tester.pump();
      expect(preview.mediaReads, 2);
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(previous.debugDisposed, isTrue);
      expect(preview.events.hasListener, isFalse);
      expect(find.byType(RawImage), findsNothing);
      media.complete(_item('med_A'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 4));
      expect(find.byType(RawImage), findsNothing);
      expect(preview.videoReads, 1);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('two empty frames back off and recover without a new event', (
    tester,
  ) async {
    preview.media = (id) async => _item(id, poster: false);
    preview.video = () => const Stream.empty();
    await tester.pumpWidget(preview.home());
    preview.events.add(_event('med_A'));
    await tester.pump(_settle);
    await tester.pump(const Duration(seconds: 65));
    expect(preview.videoReads, 2);
    preview.video = () => Stream.value(_image());
    await tester.pump(const Duration(seconds: 129));
    expect(preview.videoReads, 2);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(preview.videoReads, 3);
    expect(find.text('Video still'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a refused video waits for fresh access and a different grant', (
    tester,
  ) async {
    preview.media = (id) async => _item(id, poster: false);
    preview.video = () => Stream.error(VideoStillRejected.grant);
    await tester.pumpWidget(preview.home());
    preview.events.add(_event('med_A'));
    await tester.pump(_settle);
    await tester.pump(const Duration(seconds: 65));
    expect(preview.videoReads, 1);
    expect(find.byType(RawImage), findsNothing);

    await tester.pump(const Duration(seconds: 129));
    final allowed = Completer<bool>();
    preview.gate = allowed.future;
    preview.video = () => Stream.value(_image());
    preview.playback = () => Stream.value(
      _event(
        'med_A',
        resolved: true,
        video: _video.replaceFirst('sig=s', 'sig=fresh'),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    expect(preview.videoReads, 1);
    allowed.complete(true);
    await tester.pump();
    await tester.pump();
    expect(preview.videoReads, 2);
    expect(find.byType(RawImage), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a new signature alone cannot fix an unusable video prefix', (
    tester,
  ) async {
    var version = 1;
    preview.media = (id) async => _item(id, poster: false, version: version);
    preview.video = () => Stream.error(VideoStillRejected.sample);
    await tester.pumpWidget(preview.home());
    preview.events.add(_event('med_A'));
    await tester.pump(_settle);
    preview.playback = () => Stream.value(
      _event(
        'med_A',
        resolved: true,
        video: _video.replaceFirst('sig=s', 'sig=fresh'),
      ),
    );
    await tester.pump(const Duration(seconds: 65));
    expect(preview.videoReads, 1);
    version++;
    preview.video = () => Stream.value(_image());
    await tester.pump(const Duration(seconds: 130));
    await tester.pump();
    expect(preview.videoReads, 2);
    expect(find.byType(RawImage), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('rejected samples are forgotten on a target switch and exit', (
    tester,
  ) async {
    preview.media = (id) async => _item(id, poster: false);
    preview.video = () => Stream.error(VideoStillRejected.sample);
    await tester.pumpWidget(preview.home());
    preview.events.add(_event('med_A'));
    await tester.pump(_settle);
    preview.events.add(_event('med_B'));
    preview.playback = () => Stream.value(_event('med_B', resolved: true));
    await tester.pump(_settle);
    expect(preview.videoReads, 2);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(minutes: 10));
    expect(preview.videoReads, 2);
    preview.video = () => Stream.value(_image());
    await tester.pumpWidget(preview.home());
    preview.events.add(_event('med_B'));
    await tester.pump(_settle);
    await tester.pump();
    expect(preview.videoReads, 3);
    expect(find.byType(RawImage), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  void useAlist() {
    const provider = SourceProvider.SOURCE_PROVIDER_ALIST;
    preview.media = (id) async => _item(id, poster: false, provider: provider);
    preview.playback = () => Stream.value(
      _event(
        'med_A',
        provider: provider,
        resolved: true,
        video: '/api/playback-providers/room_A/alist/v1/files/direct/0?sig=s&uid=showcase-user&exp=4102444800',
      ),
    );
  }

  testWidgets(
    'a paused current episode requires history, progress and a server frame',
    (tester) async {
      useAlist();
      await tester.pumpWidget(preview.home());
      Future<void> pause(
        String cursor,
        double position, {
        String id = 'med_A',
      }) async {
        preview.events.add(
          _event(
            id,
            playing: false,
            cursor: cursor,
            position: position,
            provider: SourceProvider.SOURCE_PROVIDER_ALIST,
          ),
        );
        await tester.pump(_settle);
        await tester.pump();
      }

      for (final position in [0.0, -1.0, double.nan, double.infinity]) {
        await pause('history-A', position);
      }
      await pause(' ', 34);
      expect(preview.mediaReads, 0);
      expect(find.byType(CinemaBackdrop), findsOneWidget);
      await pause('history-A', 34);
      expect(find.text('Video still'), findsOneWidget);
      expect(preview.serverReads, 1);
      final image = tester.widget<RawImage>(find.byType(RawImage)).image!;
      await pause('history-A', 35);
      expect(preview.serverReads, 1);
      await pause('history-B', 19, id: 'med_B');
      expect(image.debugDisposed, isTrue);
      expect(
        preview.serverReads,
        1,
        reason: 'stale resource still points at episode A',
      );
      expect(preview.videoReads, 0);
      expect(find.byType(RawImage), findsNothing);
      expect(find.byType(CinemaBackdrop), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'pausing discards a browser frame without server history verification',
    (tester) async {
      await tester.pumpWidget(preview.home());
      preview.events.add(_event('med_A', cursor: 'history-A'));
      await tester.pump(_settle);
      await tester.pump();
      final image = tester.widget<RawImage>(find.byType(RawImage)).image!;
      preview.events.add(
        _event('med_A', playing: false, cursor: 'history-A', position: 22),
      );
      await tester.pump(_settle);
      expect(image.debugDisposed, isTrue);
      expect(find.byType(CinemaBackdrop), findsOneWidget);
      expect(preview.videoReads, 1);
      expect(preview.serverReads, 0);
      await tester.pumpWidget(const SizedBox());
    },
  );

  Future<Completer<bool>> pendingRetryAccess(WidgetTester tester) async {
    useAlist();
    preview.frame = () => Stream.error(const PreviewUnavailable());
    await tester.pumpWidget(preview.home());
    preview.events.add(
      _event('med_A', provider: SourceProvider.SOURCE_PROVIDER_ALIST),
    );
    await tester.pump(_settle);
    final access = Completer<bool>();
    preview.gate = access.future;
    await tester.pump(const Duration(seconds: 5));
    expect(preview.accessChecks, 2);
    expect(preview.events.hasListener, isTrue);
    expect(preview.playbackReads, 1);
    return access;
  }

  testWidgets('retry access rejection releases the public watch immediately', (
    tester,
  ) async {
    final access = await pendingRetryAccess(tester);
    access.completeError(StateError('room access denied'));
    await tester.pump();
    expect(preview.events.hasListener, isFalse);
    preview.events.add(_event('med_B'));
    await tester.pump(const Duration(minutes: 5));
    expect(preview.accessChecks, 2);
    expect(preview.mediaReads, 1);
    expect(preview.playbackReads, 1);
    expect(find.byType(RawImage), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('stale retry access rejection cannot remove new artwork', (
    tester,
  ) async {
    final access = await pendingRetryAccess(tester);
    preview.gate = null;
    preview.media = (id) async => _item(id);
    preview.playback = () => Stream.value(_event('med_B', resolved: true));
    preview.events.add(_event('med_B'));
    await tester.pump(_settle);
    await tester.pump();
    final image = tester.widget<RawImage>(find.byType(RawImage)).image!;
    access.completeError(StateError('old lookup failed'));
    await tester.pump();
    expect(preview.events.hasListener, isTrue);
    expect(tester.widget<RawImage>(find.byType(RawImage)).image, same(image));
    expect(image.debugDisposed, isFalse);
    expect(preview.playbackReads, 2);
    await tester.pumpWidget(const SizedBox());
    expect(image.debugDisposed, isTrue);
  });

  testWidgets('retry access failure after backgrounding cannot deny a return', (
    tester,
  ) async {
    final access = await pendingRetryAccess(tester);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(preview.events.hasListener, isFalse);
    preview.gate = null;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(preview.accessChecks, 3);
    access.completeError(StateError('previous access check'));
    await tester.pump();
    expect(preview.events.hasListener, isTrue);
    expect(preview.playbackReads, 1);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a transient retry access failure keeps the backoff', (
    tester,
  ) async {
    final access = await pendingRetryAccess(tester);
    preview.gate = null;
    preview.frame = () => Stream.value((image: _image(), frameId: 'a' * 32));
    access.completeError(TimeoutException('offline'));
    await tester.pump();
    expect(preview.events.hasListener, isTrue);
    await tester.pump(const Duration(seconds: 129));
    expect(preview.playbackReads, 1);
    await tester.pump(const Duration(seconds: 1));
    await tester.pump();
    expect(preview.playbackReads, 2);
    expect(find.byType(RawImage), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'a public AList response arriving after a privacy change is discarded',
    (tester) async {
      useAlist();
      final pending = Completer<SpotlightFrame>();
      preview.frame = () => Stream.fromFuture(pending.future);
      await tester.pumpWidget(preview.home());
      preview.events.add(
        _event('med_A', provider: SourceProvider.SOURCE_PROVIDER_ALIST),
      );
      await tester.pump(_settle);
      expect(preview.playbackReads, 1);
      preview.visible = false;
      final pixels = _image();
      pending.complete((image: pixels, frameId: 'a' * 32));
      await tester.pumpAndSettle();
      expect(pixels.debugDisposed, isTrue);
      expect(find.byType(RawImage), findsNothing);
      expect(preview.events.hasListener, isFalse);
      await tester.pump(const Duration(minutes: 3));
      expect((preview.playbackReads, preview.videoReads), (1, 0));
    },
  );

  testWidgets(
    'a switch immediately releases pixels waiting for a public check',
    (tester) async {
      final request = Completer<bool>();
      preview.visibilityGate = request.future;
      final previous = _image();
      preview.video = () => Stream.value(previous);
      await tester.pumpWidget(preview.home());
      preview.events.add(_event('med_A'));
      await tester.pump(_settle);
      expect(preview.visibilityChecks, 1);
      expect(find.byType(RawImage), findsNothing);
      preview.visibilityGate = null;
      final next = _image();
      preview.playback = () => Stream.value(_event('med_B', resolved: true));
      preview.video = () => Stream.value(next);
      preview.events.add(_event('med_B'));
      expect(previous.debugDisposed, isTrue);
      await tester.pump(_settle);
      await tester.pump();
      request.complete(false);
      await tester.pump();
      expect(tester.widget<RawImage>(find.byType(RawImage)).image, same(next));
      await tester.pumpWidget(const SizedBox());
      expect(next.debugDisposed, isTrue);
    },
  );

  testWidgets('a revoked AList credential clears an unchanged library item', (
    tester,
  ) async {
    const provider = SourceProvider.SOURCE_PROVIDER_ALIST;
    useAlist();
    await tester.pumpWidget(preview.home());
    preview.events.add(_event('med_A', provider: provider));
    await tester.pump(_settle);
    await tester.pump();
    final image = tester.widget<RawImage>(find.byType(RawImage)).image!;
    await tester.pump(const Duration(seconds: 45));
    await tester.pump();
    expect(preview.stillChecks, [(_room, 'med_A', '')]);
    expect(image.debugDisposed, isTrue);
    expect(find.byType(RawImage), findsNothing);
    preview.events.add(_event('med_A', provider: provider));
    await tester.pump(_settle);
    expect(preview.playbackReads, 1);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('frame access denial never falls back to browser video', (
    tester,
  ) async {
    useAlist();
    preview.frame = () => Stream.error(const PosterAccessDenied());
    await tester.pumpWidget(preview.home());
    preview.events.add(_event('med_A'));
    await tester.pump(_settle);
    await tester.pump(const Duration(minutes: 6));
    await tester.pump();
    expect(preview.serverReads, 1);
    expect(preview.playbackReads, 1);
    expect(preview.videoReads, 0);
    expect(find.byType(RawImage), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('leaving the home route releases the image and watch', (
    tester,
  ) async {
    await tester.pumpWidget(preview.home());
    preview.events.add(_event('med_A'));
    await tester.pump(_settle);
    await tester.pump();
    final image = tester.widget<RawImage>(find.byType(RawImage)).image!;
    final nav = Navigator.of(tester.element(find.byType(HomeView)));
    unawaited(
      nav.push<void>(MaterialPageRoute(builder: (_) => const SizedBox())),
    );
    await tester.pumpAndSettle();
    expect(preview.events.hasListener, isFalse);
    expect(image.debugDisposed, isTrue);
    nav.pop();
    await tester.pumpAndSettle();
    expect(preview.events.hasListener, isTrue);
    expect(find.byType(RawImage), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'home decodes one video frame and clears a pause without history',
    (tester) async {
      await tester.pumpWidget(preview.home());
      expect(preview.events.hasListener, isTrue);
      preview.events.add(_event('med_A'));
      await tester.pump(_settle);
      await tester.pump();
      expect(find.text('Video still'), findsOneWidget);
      final image = tester.widget<RawImage>(find.byType(RawImage)).image!;
      preview.events.add(_event('med_A'));
      await tester.pumpWidget(preview.home());
      await tester.pump(_settle);
      expect(
        (
          preview.mediaReads,
          preview.serverReads,
          preview.playbackReads,
          preview.videoReads,
        ),
        (1, 0, 1, 1),
      );
      preview.events.add(_event('med_A', playing: false));
      await tester.pump();
      expect(find.byType(RawImage), findsNothing);
      expect(image.debugDisposed, isTrue);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('playback metadata poster is ignored in favor of the video', (
    tester,
  ) async {
    preview.media = (id) async => _item(id, poster: false);
    preview.playback = () =>
        Stream.value(_event('med_A', resolved: true, art: true));
    await tester.pumpWidget(preview.home());
    preview.events.add(_event('med_A'));
    await tester.pump(_settle);
    await tester.pump();
    expect(find.text('Video still'), findsOneWidget);
    expect((preview.playbackReads, preview.videoReads), (1, 1));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a stale episode snapshot cannot supply the new room image', (
    tester,
  ) async {
    await tester.pumpWidget(preview.home());
    preview.events.add(_event('med_A'));
    await tester.pump(_settle);
    await tester.pump();
    expect(find.text('Video still'), findsOneWidget);
    expect(find.text('Library poster'), findsNothing);
    expect((preview.playbackReads, preview.videoReads), (1, 1));
    preview.events.add(_event('med_B'));
    await tester.pump();
    expect(find.byType(RawImage), findsNothing);
    await tester.pump(_settle);
    expect(preview.videoReads, 1, reason: 'stale A snapshot cannot supply B');
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets(
    'no image on permission denial, decoder failure or foreign state',
    (tester) async {
      await tester.pumpWidget(preview.home());
      preview.events.add(_event('med_A', room: 'room_B'));
      await tester.pump(_settle);
      expect(preview.mediaReads, 0);
      preview.media = (_) async => throw StateError('denied');
      preview.events.add(_event('med_B'));
      await tester.pump(_settle);
      expect(preview.playbackReads, 0);
      preview.media = (id) async => _item(id, poster: false);
      preview.video = () => const Stream.empty();
      preview.events.add(_event('med_A'));
      await tester.pump(_settle);
      await tester.pump();
      expect(preview.videoReads, 1);
      expect(find.byType(RawImage), findsNothing);
      expect(find.text('Room'), findsWidgets);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'late response cannot paint after switch, revocation clears image',
    (tester) async {
      final old = Completer<RoomMediaItem>();
      preview.playback = () => Stream.value(_event('med_B', resolved: true));
      preview.media = (id) async => id == 'med_A' ? old.future : _item(id);
      await tester.pumpWidget(preview.home());
      preview.events.add(_event('med_A'));
      await tester.pump(_settle);
      preview.events.add(_event('med_B'));
      await tester.pump(_settle);
      await tester.pump();
      old.complete(_item('med_A'));
      await tester.pump();
      expect(preview.videoReads, 1);
      expect(find.text('Video still'), findsOneWidget);
      preview.allowed = false;
      await tester.pump(const Duration(seconds: 45));
      await tester.pump();
      expect(find.byType(RawImage), findsNothing);
      expect(preview.events.hasListener, isFalse);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets(
    'a new session in the same room releases the previous image and pending read',
    (tester) async {
      final next = _Preview(2);
      addTearDown(next.events.close);
      await tester.pumpWidget(preview.home());
      preview.events.add(_event('med_A'));
      await tester.pump(_settle);
      await tester.pump();
      final image = tester.widget<RawImage>(find.byType(RawImage)).image!;
      await tester.pumpWidget(next.home());
      expect(image.debugDisposed, isTrue);
      expect(preview.events.hasListener, isFalse);
      expect(find.byType(RawImage), findsNothing);
      final lateMedia = Completer<RoomMediaItem>();
      next.media = (_) => lateMedia.future;
      next.events.add(_event('med_A'));
      await tester.pump(_settle);
      await tester.pumpWidget(next.home(signedIn: false));
      lateMedia.complete(_item('med_A'));
      await tester.pump();
      expect(next.videoReads, 0);
      expect(find.byType(RawImage), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('cancel pending decode on logout and skip private rooms', (
    tester,
  ) async {
    final pending = StreamController<ui.Image>();
    preview.video = () => pending.stream;
    await tester.pumpWidget(preview.home(private: true));
    expect(preview.events.hasListener, isFalse);
    await tester.pumpWidget(preview.home());
    preview.events.add(_event('med_A'));
    await tester.pump(_settle);
    expect(pending.hasListener, isTrue);
    await tester.pumpWidget(preview.home(signedIn: false));
    expect(preview.events.hasListener, isFalse);
    expect(pending.hasListener, isFalse);
    unawaited(pending.close());
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('disconnect discards artwork, repeated changes are coalesced', (
    tester,
  ) async {
    await tester.pumpWidget(preview.home());
    preview.playback = () => Stream.value(_event('med_C', resolved: true));
    for (final id in ['med_A', 'med_B', 'med_C']) {
      preview.events.add(_event(id));
      await tester.pump(const Duration(milliseconds: 30));
    }
    await tester.pump(_settle);
    await tester.pump();
    expect(preview.videoReads, 1);
    expect(find.text('Video still'), findsOneWidget);
    preview.events.add(const RoomResourceWatchFailed(message: '', code: 403));
    await tester.pump();
    expect(preview.events.hasListener, isFalse);
    expect(find.byType(RawImage), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
