import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/contracts/account_models.dart';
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
  bool resolved = false,
  bool art = false,
  String room = _room,
}) => RoomResourceChanged(
  version: '1',
  snapshot: SyncTvPlaybackStatus(
    isPlaying: playing,
    playingMediaId: id,
    entry: RoomPlaybackEntry(
      id: id,
      roomId: room,
      name: '',
      type: 'mp4',
      url: resolved ? _video : '',
      sourceProvider: _provider,
      metadata: art ? {'playbackMetadata': _art} : const {},
    ),
  ),
);

RoomMediaItem _item(String id, {bool poster = true}) => RoomMediaItem(
  id: id,
  name: '',
  url: '',
  roomId: _room,
  sourceProvider: _provider,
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
  int mediaReads = 0;
  int playbackReads = 0;
  int posterReads = 0;
  int videoReads = 0;
  Future<RoomMediaItem> Function(String) media = (id) async => _item(id);
  Stream<PlaybackNotice> Function() playback = () =>
      Stream.value(_event('med_A', resolved: true));
  Stream<ui.Image> Function() poster = () => Stream.value(_image());
  Stream<ui.Image> Function() video = () => Stream.value(_image());

  late final session = SpotlightSession(
    generation: generation,
    server: Uri.parse('https://example.test'),
    isCurrent: () => current,
    checkAccess: (_) async => allowed,
    watchState: (_) => events.stream,
    getMedia: (_, id) {
      mediaReads++;
      return media(id);
    },
    watchPlayback: (_) {
      playbackReads++;
      return playback();
    },
    poster: (uri) {
      posterReads++;
      return poster();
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

  testWidgets('poster access denial never requests the video', (tester) async {
    preview.poster = () => Stream.error(const PosterAccessDenied());
    await tester.pumpWidget(preview.home());
    preview.events.add(_event('med_A'));
    await tester.pump(_settle);
    await tester.pump();
    expect(preview.posterReads, 1);
    expect(preview.playbackReads, 0);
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

  testWidgets('home holds one decoded poster, skips video and drops on pause', (
    tester,
  ) async {
    await tester.pumpWidget(preview.home());
    expect(preview.events.hasListener, isTrue);
    preview.events.add(_event('med_A'));
    await tester.pump(_settle);
    await tester.pump();
    expect(find.text('Library poster'), findsOneWidget);
    final image = tester.widget<RawImage>(find.byType(RawImage)).image!;
    preview.events.add(_event('med_A'));
    await tester.pumpWidget(preview.home());
    await tester.pump(_settle);
    expect(
      (
        preview.mediaReads,
        preview.posterReads,
        preview.playbackReads,
        preview.videoReads,
      ),
      (1, 1, 0, 0),
    );
    preview.events.add(_event('med_A', playing: false));
    await tester.pump();
    expect(find.byType(RawImage), findsNothing);
    expect(image.debugDisposed, isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('playback metadata poster takes precedence over video', (
    tester,
  ) async {
    preview.media = (id) async => _item(id, poster: false);
    preview.playback = () =>
        Stream.value(_event('med_A', resolved: true, art: true));
    await tester.pumpWidget(preview.home());
    preview.events.add(_event('med_A'));
    await tester.pump(_settle);
    await tester.pump();
    expect(find.text('Library poster'), findsOneWidget);
    expect((preview.playbackReads, preview.videoReads), (1, 0));
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('poster decode failure tries only the authorized current video', (
    tester,
  ) async {
    preview.poster = () => const Stream.empty();
    await tester.pumpWidget(preview.home());
    preview.events.add(_event('med_A'));
    await tester.pump(_settle);
    await tester.pump();
    expect(find.text('Video still'), findsOneWidget);
    expect(find.text('Library poster'), findsNothing);
    expect((preview.posterReads, preview.videoReads), (1, 1));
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
      preview.media = (id) async => id == 'med_A' ? old.future : _item(id);
      await tester.pumpWidget(preview.home());
      preview.events.add(_event('med_A'));
      await tester.pump(_settle);
      preview.events.add(_event('med_B'));
      await tester.pump(_settle);
      await tester.pump();
      old.complete(_item('med_A'));
      await tester.pump();
      expect(preview.posterReads, 1);
      expect(find.text('Library poster'), findsOneWidget);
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
      expect(next.posterReads, 0);
      expect(find.byType(RawImage), findsNothing);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('cancel pending decode on logout and skip private rooms', (
    tester,
  ) async {
    final pending = StreamController<ui.Image>();
    preview.poster = () => pending.stream;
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
    for (final id in ['med_A', 'med_B', 'med_C']) {
      preview.events.add(_event(id));
      await tester.pump(const Duration(milliseconds: 30));
    }
    await tester.pump(_settle);
    await tester.pump();
    expect(preview.posterReads, 1);
    expect(find.text('Library poster'), findsOneWidget);
    preview.events.add(const RoomResourceWatchFailed(message: '', code: 403));
    await tester.pump();
    expect(preview.events.hasListener, isFalse);
    expect(find.byType(RawImage), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });
}
