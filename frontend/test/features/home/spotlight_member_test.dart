import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/contracts/proto_mapping.dart';
import 'package:synctv_app/contracts/room_management_models.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/features/home/application/spotlight_controller.dart';
import 'package:synctv_app/features/home/application/spotlight_session.dart';
import 'package:synctv_app/features/home/domain/spotlight_policy.dart';
import 'package:synctv_app/src/generated/proto/client.pb.dart' as client;
import 'package:synctv_app/src/generated/proto/common.pbenum.dart';
import 'package:synctv_app/src/generated/proto/source_config.pbenum.dart';

const _room = 'room_1';
const _viewer = 'usr_2';
const _playlist = 'pl_1';
const _available = client.ResourceAvailability.RESOURCE_AVAILABILITY_AVAILABLE;
const _enter = client.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_ENTER;
const _alist = SourceProvider.SOURCE_PROVIDER_ALIST;
const _base = 'https://example.test';
const _files = '/api/playback-providers/$_room/alist/v1/files';
const _query = '?sig=test&uid=$_viewer&exp=4102444800';
const _direct = '$_base$_files/direct/0$_query';
const _wrapper =
    '$_base/api/violet-mkv/v1/master.m3u8$_files/violet_mkv/0$_query';
const _settle = Duration(milliseconds: 250);

// SHA-256 of each fixture's ProviderTarget::stable_bytes() on the server.
const _first =
    '4d204c2f9a04fad7cea87dc14bdc4d168c1de455335f2343c6a28ebb4f05eb8a';
const _second =
    'ecd01a6d1ef764976f5a7c27cc6b595e2188e4f15ffef3cda0d00376404a1ab9';

SyncTvRoom _member({bool visible = true}) => SyncTvRoom(
  roomId: _room,
  roomName: '',
  creatorId: 'usr_1',
  joined: true,
  status: RoomStatus.ROOM_STATUS_ACTIVE,
  availability: _available,
  hasExplicitVisibility: visible,
  isPublic: false,
  needPassword: true,
  needVerify: true,
  myPermissions: RoomEffectivePermissions.browseLibrary,
);

RoomPlaylistItem _library({
  bool restricted = false,
  int version = 1,
}) => RoomPlaylistItem(
  id: _playlist,
  roomId: _room,
  name: '',
  creator: 'usr_1',
  availability: _available,
  sourceProvider: _alist,
  browseAccessMode: restricted
      ? client.PlaylistBrowseAccessMode.PLAYLIST_BROWSE_ACCESS_MODE_CREATOR_ONLY
      : client
            .PlaylistBrowseAccessMode
            .PLAYLIST_BROWSE_ACCESS_MODE_ROOM_MEMBERS,
  metadata: const {'isDynamic': true},
  version: version,
);

PlaybackNotice _state(
  String hash, {
  double position = 0,
  bool playing = true,
  String cursor = '',
  int? version,
}) {
  final target = providerTargetToBase64(
    client.ProviderTarget(
      alist: client.AlistTarget(
        relativePath: hash == _second ? '/episode-02.mkv' : '/episode-01.mp4',
      ),
    ),
  );
  return RoomResourceChanged(
    version: '1',
    snapshot: SyncTvPlaybackStatus(
      isPlaying: playing,
      version: version,
      historyCursorId: cursor,
      currentTime: position,
      playingPlaylistId: _playlist,
      targetHash: hash,
      entry: RoomPlaybackEntry(
        roomId: _room,
        id: target,
        subPath: target,
        parentId: _playlist,
        name: '',
        url: '',
      ),
    ),
  );
}

// A resolved watch carries the playlist ID and signed resource, without
// replaying the timing fields or the encoded target from playback-state.
PlaybackNotice _snapshot({
  String url = _direct,
  String id = _playlist,
  String title = '',
}) {
  final playback = client.Playback(
    roomId: _room,
    playlistId: id,
    name: title,
    provider: _alist,
    defaultMode: 'proxy_direct',
  );
  playback.playbackInfos['proxy_direct'] = client.PlaybackInfo(
    medias: [
      client.PlaybackMedia(url: url, format: url == _wrapper ? 'hls' : 'mp4'),
    ],
  );
  return RoomResourceChanged(
    version: '1',
    snapshot: SyncTvPlaybackStatus(
      entry: RoomMediaEntry.fromPlaybackProto(playback),
    ),
  );
}

ui.Image _frame() {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder);
  final picture = recorder.endRecording();
  final image = picture.toImageSync(8, 4);
  picture.dispose();
  return image;
}

class _Preview {
  final events = StreamController<PlaybackNotice>.broadcast(sync: true);
  final requests = <(Uri, String)>[];
  bool current = true;
  bool allowed = true;
  Future<bool>? gate;
  Future<bool>? visibility;
  RoomPlaylistItem item = _library();
  PlaybackNotice playback = _snapshot();
  Stream<ui.Image>? pending;
  StillAccess checkResult = StillAccess.current;
  final checked = <String?>[];
  int playbackReads = 0;
  int fallbacks = 0;
  int settled = 0;
  final histories = <String>[];
  Stream<SpotlightPreview>? stopped;

  late final controller = SpotlightController(
    SpotlightSession(
      userId: _viewer,
      memberOnly: true,
      server: Uri.parse(_base),
      isCurrent: () => current,
      checkAccess: (_) => gate ?? Future.value(allowed),
      checkMemberVisibility: (_) => visibility ?? Future.value(allowed),
      watchState: (_) => events.stream,
      stoppedStill: (_, cursor) {
        histories.add(cursor);
        return stopped ??
            Stream.value((
              frame: (image: _frame(), frameId: '7' * 32),
              title: 'episode-01.mp4',
            ));
      },
      checkStoppedStill: (_, cursor, frameId) async {
        checked.add(frameId);
        return checkResult;
      },
      getPlaylist: (_, _) async => item,
      watchPlayback: (_) {
        playbackReads++;
        return Stream.value(playback);
      },
      alistStill: (uri, hash) {
        requests.add((uri, hash));
        final id = requests.length.toString().padLeft(32, '0');
        return (pending ?? Stream.value(_frame())).map(
          (image) => (image: image, frameId: id),
        );
      },
      checkAlistStill: (_, _, _, frameId) async {
        checked.add(frameId);
        return checkResult;
      },
      getMedia: (_, _) async {
        fallbacks++;
        throw StateError('Unexpected static media');
      },
      still: (_, _) => _unexpected(),
    ),
    _room,
    onSettled: () => settled++,
  );

  Stream<ui.Image> _unexpected() {
    fallbacks++;
    return const Stream.empty();
  }

  Future<void> start(WidgetTester tester) async {
    controller.start();
    await tester.pump();
  }

  Future<void> play(WidgetTester tester, String hash) async {
    events.add(_state(hash));
    await tester.pump(_settle);
    await tester.pump();
  }
}

void _testPreview(
  String description,
  Future<void> Function(WidgetTester tester, _Preview preview) verify,
) {
  testWidgets(description, (tester) async {
    final preview = _Preview();
    try {
      await verify(tester, preview);
      expect(preview.fallbacks, 0);
    } finally {
      preview.controller.dispose();
      await preview.events.close();
    }
  });
}

void main() {
  _testPreview('a valid empty state releases its first slot only once', (
    tester,
    p,
  ) async {
    await p.start(tester);
    expect(p.settled, 0);
    p.events.add(_state(_first, playing: false));
    expect(p.settled, 1);
    await p.play(tester, _second);
    expect(p.controller.image, isNotNull);
    expect(p.settled, 1);
  });

  _testPreview('a valid no-image response releases its first slot', (
    tester,
    p,
  ) async {
    p.pending = const Stream.empty();
    await p.start(tester);
    await p.play(tester, _first);
    expect(p.controller.image, isNull);
    expect(p.settled, 1);
  });

  _testPreview('a denied item leaves room for the next visible card', (
    tester,
    p,
  ) async {
    p.pending = Stream.error(StateError('unavailable entry'));
    await p.start(tester);
    await p.play(tester, _first);
    expect(p.settled, 1);
    expect(p.controller.image, isNull);
    expect(p.controller.mediaName, isNull);
    expect(p.events.hasListener, isTrue);
    p.pending = null;
    await p.play(tester, _second);
    expect(p.controller.image, isNotNull);
    expect(p.settled, 1);
  });

  _testPreview(
    'a source edit invalidates a displayed episode on the light check',
    (tester, p) async {
      await p.start(tester);
      p.playback = _snapshot(title: 'episode-01.mp4');
      await p.play(tester, _first);
      final prior = p.controller.image!;
      p.item = _library(version: 2);
      p.pending = const Stream.empty();
      await tester.pump(const Duration(seconds: 15));
      await tester.pump();
      expect(prior.debugDisposed, isTrue);
      expect(p.controller.image, isNull);
      expect(p.controller.mediaName, isNull);
    },
  );

  _testPreview('a removed member cannot display decoded pixels or a title', (
    tester,
    p,
  ) async {
    final pending = Completer<bool>();
    p.visibility = pending.future;
    p.playback = _snapshot(title: 'episode-01.mp4');
    await p.start(tester);
    await p.play(tester, _first);
    expect(p.requests, hasLength(1));
    expect(p.controller.image, isNull);
    expect(p.controller.mediaName, isNull);
    pending.complete(false);
    await tester.pump();
    expect(p.settled, 0);
    expect(p.events.hasListener, isFalse);
    expect(p.controller.image, isNull);
    expect(p.controller.mediaName, isNull);
  });

  _testPreview(
    'a delayed prior playback version cannot replace a new episode',
    (tester, p) async {
      await p.start(tester);
      p.playback = _snapshot(title: 'episode-02.mkv');
      p.events.add(_state(_second, version: 12));
      await tester.pump(_settle);
      await tester.pump();
      final current = p.controller.image!;
      p.events.add(_state(_first, version: 11));
      await tester.pump(_settle);
      expect(p.controller.image, same(current));
      expect(p.controller.mediaName, 'episode-02.mkv');
      expect(p.requests, hasLength(1));
    },
  );
  PlaybackNotice stopped(String cursor) => RoomResourceChanged(
    version: '3',
    snapshot: SyncTvPlaybackStatus(historyCursorId: cursor),
  );

  _testPreview(
    'only a fully stopped authorized cursor can restore the last episode',
    (tester, p) async {
      await p.start(tester);
      for (final cursor in ['', 'med_A', 'ph_x/y', 'ph_x?m=1']) {
        p.events.add(stopped(cursor));
        await tester.pump(_settle);
      }
      expect(p.histories, isEmpty);
      p.events.add(stopped('ph_1'));
      await tester.pump(_settle);
      await tester.pump();
      final previous = p.controller.image!;
      expect(p.histories, ['ph_1']);
      expect(p.controller.mediaName, 'episode-01.mp4');
      expect(p.playbackReads, 0);
      expect(p.requests, isEmpty);
      p.events.add(_state(_second, playing: false, cursor: 'ph_2'));
      expect(previous.debugDisposed, isTrue);
      expect(p.controller.image, isNull);
      expect(p.controller.mediaName, isNull);
      await tester.pump(_settle);
      expect(p.histories, ['ph_1']);
    },
  );

  _testPreview(
    'a late stopped request cannot rename or paint the next episode',
    (tester, p) async {
      await p.start(tester);
      final pending = StreamController<SpotlightPreview>.broadcast(sync: true);
      p.stopped = pending.stream;
      p.events.add(stopped('ph_1'));
      await tester.pump(_settle);
      expect(pending.hasListener, isTrue);
      p.playback = _snapshot(title: 'episode-02.mkv');
      await p.play(tester, _second);
      expect(pending.hasListener, isFalse);
      unawaited(pending.close());
      expect(p.controller.mediaName, 'episode-02.mkv');
      expect(p.controller.image, isNotNull);
      p.current = false;
      expect(p.controller.mediaName, isNull);
      expect(p.controller.image, isNull);
    },
  );

  _testPreview('revoking history access clears both title and pixels', (
    tester,
    p,
  ) async {
    await p.start(tester);
    p.events.add(stopped('ph_1'));
    await tester.pump(_settle);
    await tester.pump();
    final prior = p.controller.image!;
    p.checkResult = StillAccess.denied;
    await tester.pump(const Duration(seconds: 15));
    expect(prior.debugDisposed, isTrue);
    expect(p.controller.image, isNull);
    expect(p.controller.mediaName, isNull);
    expect(p.checked, ['7' * 32]);
  });

  _testPreview(
    'empty verified video leaves a title and never reuses a previous image',
    (tester, p) async {
      await p.start(tester);
      await p.play(tester, _first);
      final prior = p.controller.image!;
      p.stopped = Stream.value((frame: null, title: 'black.mp4'));
      p.events.add(stopped('ph_2'));
      await tester.pump(_settle);
      await tester.pump();
      expect(prior.debugDisposed, isTrue);
      expect(p.controller.image, isNull);
      expect(p.controller.mediaName, 'black.mp4');
      await tester.pump(const Duration(seconds: 15));
      expect(p.histories, ['ph_2']);
      expect(p.checked, [null]);
      expect(p.controller.mediaName, 'black.mp4');
      p.checkResult = StillAccess.denied;
      await tester.pump(const Duration(seconds: 15));
      expect(p.controller.mediaName, isNull);
      p.events.add(stopped(''));
      expect(p.controller.mediaName, isNull);
    },
  );

  test('private room previews are confined to eligible member cards', () {
    final room = _member();
    final found = room.copyWith(discoveryAccess: _enter);
    bool can(
      List<SyncTvRoom> memberships, {
      List<SyncTvRoom> discovery = const [],
      String user = _viewer,
    }) => canPreviewMemberRoom(
      roomId: _room,
      userId: user,
      memberships: memberships,
      discovery: discovery,
    );
    expect(can([room]), isTrue);
    expect(can([room], discovery: [found]), isTrue);
    expect(can([room], discovery: [found.copyWith(roomId: 'room_2')]), isTrue);
    expect(
      canPreviewRoom(
        roomId: _room,
        userId: _viewer,
        memberships: [room],
        discovery: [found],
      ),
      isFalse,
    );
    expect(can([], discovery: [found]), isFalse);
    expect(can([room, room]), isFalse);
    expect(can([room], user: ''), isFalse);
    expect(can([room.copyWith(myPermissions: 0)]), isFalse);
    expect(can([room.copyWith(myPermissions: 0)], user: 'usr_1'), isTrue);
    for (final denied in [
      _member(visible: false).copyWith(discoveryAccess: _enter),
      found.copyWith(joined: false),
      found.copyWith(hidden: true),
      found.copyWith(isBanned: true),
      found.copyWith(creatorBlocked: true),
      found.copyWith(status: RoomStatus.ROOM_STATUS_CLOSED),
      found.copyWith(
        discoveryAccess: client.RoomDiscoveryAccess.ROOM_DISCOVERY_ACCESS_GUEST,
      ),
    ]) {
      expect(can([denied]), isFalse);
      expect(can([room], discovery: [found, denied]), isFalse);
    }
    for (final conflict in [
      room,
      found.copyWith(isPublic: true),
      found.copyWith(creatorId: 'usr_3'),
    ]) {
      expect(can([room], discovery: [conflict]), isFalse);
    }
  });

  _testPreview('member watch waits for fresh access and respects denial', (
    tester,
    p,
  ) async {
    final gate = Completer<bool>();
    p.gate = gate.future;
    await p.start(tester);
    expect(p.events.hasListener, isFalse);
    gate.complete(false);
    await tester.pump();
    expect(p.events.hasListener, isFalse);
    await p.play(tester, _first);
    expect(p.playbackReads, 0);
  });

  _testPreview('a paused member episode is reauthorized for its exact target', (
    tester,
    p,
  ) async {
    await p.start(tester);
    await p.play(tester, _first);
    final playing = p.controller.image!;
    p.events.add(_state(_first, position: 75, playing: false, cursor: 'first'));
    expect(playing.debugDisposed, isTrue);
    await tester.pump(_settle);
    final paused = p.controller.image!;
    expect(p.requests.map((r) => r.$2), [_first, _first]);
    p.pending = const Stream.empty();
    p.events.add(
      _state(_second, position: 21, playing: false, cursor: 'second'),
    );
    await tester.pump(_settle);
    expect(paused.debugDisposed, isTrue);
    expect(p.requests.last.$2, _second);
    expect(p.controller.image, isNull);
  });

  _testPreview('a seek reuses the still until 45 minutes elapse', (
    tester,
    p,
  ) async {
    await p.start(tester);
    await p.play(tester, _first);
    final frame = p.controller.image!;
    p.events.add(_state(_first, position: 1500));
    await tester.pump(const Duration(minutes: 44, seconds: 59));
    expect(p.controller.image!, same(frame));
    expect(p.requests, [(Uri.parse(_direct), _first)]);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump();
    expect(p.requests, hasLength(2));
    expect(frame.debugDisposed, isTrue);
    expect(p.controller.image, isNotNull);
  });

  _testPreview('switching targets in one playlist cancels the old decode', (
    tester,
    p,
  ) async {
    final pending = StreamController<ui.Image>();
    p.pending = pending.stream;
    await p.start(tester);
    await p.play(tester, _first);
    expect(pending.hasListener, isTrue);
    expect(p.settled, 0);
    p.pending = null;
    p.playback = _snapshot(url: _wrapper);
    p.events.add(_state(_second));
    expect(pending.hasListener, isFalse);
    expect(p.controller.image, isNull);
    unawaited(pending.close());
    await tester.pump();
    expect(p.settled, 0);
    await tester.pump(_settle);
    await tester.pump();
    expect(p.settled, 1);
    expect(p.requests, [
      (Uri.parse(_direct), _first),
      (Uri.parse('$_base$_files/violet_mkv/0$_query'), _second),
    ]);
    final image = p.controller.image!;
    p.events.add(_state(_first));
    expect(image.debugDisposed, isTrue);
    expect(p.controller.image, isNull);
  });

  _testPreview(
    'a different cached fill replaces the visible frame even when the playlist version is unchanged',
    (tester, p) async {
      await p.start(tester);
      await p.play(tester, _first);
      final displayed = p.controller.image!;
      p.checkResult = StillAccess.changed;
      await tester.pump(const Duration(seconds: 45));
      expect(p.checked, ['1'.padLeft(32, '0')]);
      expect(displayed.debugDisposed, isTrue);
      expect(p.requests, hasLength(2));
      final replacement = p.controller.image!;
      p.checkResult = StillAccess.current;
      await tester.pump(const Duration(seconds: 45));
      expect(p.checked.last, '2'.padLeft(32, '0'));
      expect(p.controller.image!, same(replacement));
      expect(p.requests, hasLength(2));
    },
  );

  _testPreview(
    'busy decoders retry after five seconds and cancel on a target switch',
    (tester, p) async {
      await p.start(tester);
      p.pending = Stream.error(const PreviewUnavailable());
      await p.play(tester, _first);
      p.pending = null;
      await tester.pump(const Duration(seconds: 4));
      expect(p.requests, hasLength(1));
      await tester.pump(const Duration(seconds: 1));
      expect(p.requests, hasLength(2));
      expect(p.controller.image, isNotNull);
      p.pending = Stream.error(const PreviewUnavailable());
      await p.play(tester, _second);
      expect(p.controller.image, isNull);
      p.pending = null;
      await p.play(tester, _first);
      await tester.pump(const Duration(minutes: 2));
      expect(p.requests.map((e) => e.$2), [_first, _first, _second, _first]);
    },
  );

  _testPreview(
    'a temporary snapshot failure refreshes the grant, access denial stops',
    (tester, p) async {
      await p.start(tester);
      p.playback = const RoomResourceWatchFailed(message: '', code: 14);
      await p.play(tester, _first);
      expect(p.requests, isEmpty);
      p.playback = _snapshot();
      await tester.pump(const Duration(seconds: 5));
      expect(p.requests, hasLength(1));
      p.playback = const RoomResourceWatchFailed(message: '', code: 7);
      await p.play(tester, _second);
      p.playback = _snapshot();
      await tester.pump(const Duration(minutes: 15));
      expect(p.requests, hasLength(1));
      expect(p.controller.image, isNull);
    },
  );

  _testPreview(
    'rejects invalid hashes, restricted playlists and stale snapshots',
    (tester, p) async {
      await p.start(tester);
      for (final hash in ['', 'bad', _first.toUpperCase()]) {
        await p.play(tester, hash);
      }
      p.item = _library(restricted: true);
      await p.play(tester, _first);
      expect(p.playbackReads, 0);
      p.item = _library();
      p.playback = _snapshot(id: 'pl_2');
      await p.play(tester, _second);
      p.playback = _snapshot(url: _direct.replaceFirst(_room, 'room_2'));
      await p.play(tester, _first);
      expect(p.playbackReads, 2);
      expect(p.requests, isEmpty);
      expect(p.controller.image, isNull);
    },
  );

  _testPreview('a playlist made creator-only loses its still', (
    tester,
    p,
  ) async {
    await p.start(tester);
    await p.play(tester, _first);
    final image = p.controller.image!;
    p.item = _library(restricted: true);
    await tester.pump(const Duration(seconds: 15));
    expect(p.controller.image, isNull);
    expect(image.debugDisposed, isTrue);
    expect(p.requests, hasLength(1));
  });

  _testPreview(
    'an old playlist snapshot cannot supply a new target and is retried',
    (tester, p) async {
      await p.start(tester);
      p.playback = _snapshot(id: 'pl_2');
      await p.play(tester, _first);
      expect(p.requests, isEmpty);
      p.playback = _snapshot();
      await tester.pump(const Duration(seconds: 5));
      expect(p.requests, [(Uri.parse(_direct), _first)]);
      expect(p.controller.image, isNotNull);
    },
  );

  _testPreview('an unavailable dynamic still never triggers browser decoding', (
    tester,
    p,
  ) async {
    p.pending = const Stream.empty();
    await p.start(tester);
    await p.play(tester, _first);
    expect(p.requests, [(Uri.parse(_direct), _first)]);
    expect(p.controller.image, isNull);
  });

  _testPreview('membership revocation stops the watch and releases pixels', (
    tester,
    p,
  ) async {
    await p.start(tester);
    await p.play(tester, _first);
    final image = p.controller.image!;
    p.allowed = false;
    await tester.pump(const Duration(seconds: 45));
    expect(p.events.hasListener, isFalse);
    expect(p.controller.image, isNull);
    expect(image.debugDisposed, isTrue);
  });

  _testPreview('logout while access is pending cannot open a watch', (
    tester,
    p,
  ) async {
    final gate = Completer<bool>();
    p.gate = gate.future;
    await p.start(tester);
    p.current = false;
    gate.complete(true);
    await tester.pump();
    expect(p.events.hasListener, isFalse);
    expect(p.requests, isEmpty);
  });

  _testPreview('expired login hides a still before the next access check', (
    tester,
    p,
  ) async {
    await p.start(tester);
    await p.play(tester, _first);
    final image = p.controller.image!;
    p.current = false;
    expect(p.controller.image, isNull);
    await tester.pump(const Duration(seconds: 45));
    expect(p.events.hasListener, isFalse);
    expect(image.debugDisposed, isTrue);
  });
}
