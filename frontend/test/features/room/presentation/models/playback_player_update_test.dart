import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/features/room/presentation/models/playback_player_update.dart';

RoomPlaybackEntry liveEntry({
  required SyncTvLiveStreamAvailability availability,
  required String generation,
  String url = 'https://example.test/live.m3u8',
}) {
  return RoomPlaybackEntry(
    id: 'med_live',
    name: 'Live',
    url: url,
    live: true,
    liveStreamAvailability: availability,
    liveStreamGenerationId: generation,
  );
}

void main() {
  test('HTTP keeps its pending MP4 seek across unchanged P2P offers', () {
    bool changed(
      String previous,
      String next, {
      String active = '',
      bool enabled = true,
    }) => playbackP2pRouteChanged(
      enabled: enabled,
      active: active,
      previousOffer: previous,
      nextOffer: next,
    );
    expect(changed('', 'a', enabled: false), isFalse);
    expect(changed('a', 'a'), isFalse);
    expect(changed('a', ''), isFalse);
    expect(changed('a', 'a', active: 'a'), isFalse);
    expect(changed('a', 'a', active: 'a', enabled: false), isTrue);
    expect(changed('a', '', active: 'a'), isTrue);
    expect(changed('', 'a'), isTrue);
    expect(changed('a', 'b'), isTrue);
    expect(changed('a', 'b', active: 'a'), isTrue);
  });

  test('MKV startup uses the latest room position within the film', () {
    final now = DateTime.fromMillisecondsSinceEpoch(12000);
    const url = '/api/violet-mkv/v1/master.m3u8/api/playback-providers/test';
    final status = SyncTvPlaybackStatus(
      entry: RoomPlaybackEntry(
        id: 'movie',
        name: 'Movie',
        url: url,
        metadata: const {'durationSeconds': 600},
      ),
      generatedAtMillis: 10000,
      isPlaying: true,
      playbackRate: 1.5,
      currentTime: 294.25,
    );
    expect(webVideoStartPosition(status, now), 297.25);
    final paused = status.copyWith(isPlaying: false);
    expect(webVideoStartPosition(paused, now), 294.25);
    expect(
      webVideoStartPosition(status.copyWith(currentTime: 599), now),
      closeTo(599.999, 0.0001),
    );
    for (final invalid in [0.0, -1.0, double.infinity, double.nan]) {
      expect(
        webVideoStartPosition(paused.copyWith(currentTime: invalid), now),
        isNull,
      );
    }
    for (final entry in [
      RoomPlaybackEntry(id: 'movie', name: 'Movie', url: '/other.m3u8'),
      RoomPlaybackEntry(id: 'live', name: 'Live', url: url, live: true),
    ]) {
      expect(webVideoStartPosition(status.copyWith(entry: entry), now), isNull);
    }
    final unprobed = status.copyWith(
      entry: RoomPlaybackEntry(id: 'movie', name: 'Movie', url: url),
    );
    expect(webVideoStartPosition(unprobed, now), 297.25);
    final file = status.copyWith(
      entry: RoomPlaybackEntry(id: 'movie', name: 'Movie', url: '/file.mp4'),
    );
    expect(webVideoStartPosition(file, now), isNull);
    expect(webVideoStartPosition(file, now, progressive: true), 297.25);
    expect(
      webVideoStartPosition(
        file.copyWith(currentTime: 250, isPlaying: false),
        now,
        progressive: true,
      ),
      250,
    );
    expect(
      webVideoStartPosition(
        file.copyWith(
          entry: liveEntry(
            availability: SyncTvLiveStreamAvailability.live,
            generation: '1',
          ),
        ),
        now,
        progressive: true,
      ),
      isNull,
    );
  });

  test('MKV route accepts a deployment prefix but ignores query text', () {
    expect(isMkvPlaybackUrl('/api/violet-mkv/v1/playlist.m3u8'), isTrue);
    expect(
      isMkvPlaybackUrl('https://example.test/tv/api/violet-mkv/v1/watch.m3u8'),
      isTrue,
    );
    expect(
      isMkvPlaybackUrl('/other?url=/api/violet-mkv/v1/watch.m3u8'),
      isFalse,
    );
  });

  test('reloading a signed URL keeps the latest room clock and rejects a different film', () {
    SyncTvPlaybackStatus status(String id, String url) => SyncTvPlaybackStatus(
      entry: RoomPlaybackEntry(id: 'med_$id', name: 'Film', url: url),
    );
    final requested = status('film', '/old');
    final current = requested.copyWith(
      isPlaying: true,
      currentTime: 32,
      version: 7,
    );
    final merged = mergeReloadedPlaybackSource(
      requested: requested,
      current: current,
      snapshot: status('film', '/new'),
    );
    expect(merged?.entry?.url, '/new');
    expect(merged?.isPlaying, isTrue);
    expect(merged?.currentTime, 32);
    expect(merged?.version, 7);
    expect(
      mergeReloadedPlaybackSource(
        requested: requested,
        current: current,
        snapshot: status('other', '/stale'),
      ),
      isNull,
    );
    expect(
      mergeReloadedPlaybackSource(
        requested: requested,
        current: status('other', '/other'),
        snapshot: status('film', '/new'),
      ),
      isNull,
    );
  });

  test('live playback retries a missed play-state synchronization', () {
    expect(
      playbackSyncCorrectionRequired(
        isLive: true,
        targetIsPlaying: true,
        playerIsPlaying: false,
        positionRequiresCorrection: false,
      ),
      isTrue,
    );
    expect(
      playbackSyncCorrectionRequired(
        isLive: true,
        targetIsPlaying: true,
        playerIsPlaying: true,
        positionRequiresCorrection: true,
      ),
      isFalse,
    );
  });

  test('on-demand playback retries state and position mismatches', () {
    expect(
      playbackSyncCorrectionRequired(
        isLive: false,
        targetIsPlaying: false,
        playerIsPlaying: true,
        positionRequiresCorrection: false,
      ),
      isTrue,
    );
    expect(
      playbackSyncCorrectionRequired(
        isLive: false,
        targetIsPlaying: true,
        playerIsPlaying: true,
        positionRequiresCorrection: true,
      ),
      isTrue,
    );
  });

  test('live providers without managed RTMP state remain playable', () {
    final entry = RoomPlaybackEntry(
      id: 'med_provider_live',
      name: 'Provider live',
      url: 'https://example.test/provider-live.m3u8',
      live: true,
    );

    expect(entry.liveStreamAvailability, isNull);
    expect(entry.isLiveStreamPlayable, isTrue);
  });

  test(
    'unspecified managed RTMP state waits for an authoritative snapshot',
    () {
      final entry = liveEntry(
        availability: SyncTvLiveStreamAvailability.unspecified,
        generation: '',
      );

      expect(entry.isLiveStreamPlayable, isFalse);
    },
  );

  test('offline live snapshots drain a player that has produced media', () {
    final previous = liveEntry(
      availability: SyncTvLiveStreamAvailability.live,
      generation: 'generation-1',
    );

    expect(
      playbackPlayerUpdateAction(
        previous: previous,
        next: liveEntry(
          availability: SyncTvLiveStreamAvailability.offline,
          generation: '',
        ),
        hasController: true,
        controllerHasPlayed: true,
        isDrainingEndedLiveStream: false,
        samePlayerSource: true,
      ),
      PlaybackPlayerUpdateAction.drain,
    );
  });

  test('offline live snapshots dispose a player without playback progress', () {
    final previous = liveEntry(
      availability: SyncTvLiveStreamAvailability.live,
      generation: 'generation-1',
    );

    expect(
      playbackPlayerUpdateAction(
        previous: previous,
        next: liveEntry(
          availability: SyncTvLiveStreamAvailability.offline,
          generation: '',
        ),
        hasController: true,
        controllerHasPlayed: false,
        isDrainingEndedLiveStream: false,
        samePlayerSource: true,
      ),
      PlaybackPlayerUpdateAction.dispose,
    );
  });

  test('repeated offline snapshots keep draining the same live media', () {
    final offline = liveEntry(
      availability: SyncTvLiveStreamAvailability.offline,
      generation: '',
    );

    expect(
      playbackPlayerUpdateAction(
        previous: offline,
        next: offline,
        hasController: true,
        controllerHasPlayed: true,
        isDrainingEndedLiveStream: true,
        samePlayerSource: true,
      ),
      PlaybackPlayerUpdateAction.drain,
    );
  });

  test('new live generation reloads an unchanged URL', () {
    final previous = liveEntry(
      availability: SyncTvLiveStreamAvailability.live,
      generation: 'generation-1',
    );
    final next = liveEntry(
      availability: SyncTvLiveStreamAvailability.live,
      generation: 'generation-2',
    );

    expect(
      playbackPlayerUpdateAction(
        previous: previous,
        next: next,
        hasController: true,
        controllerHasPlayed: true,
        isDrainingEndedLiveStream: false,
        samePlayerSource: true,
      ),
      PlaybackPlayerUpdateAction.reload,
    );
  });

  test('new live generation interrupts an offline drain', () {
    final previous = liveEntry(
      availability: SyncTvLiveStreamAvailability.offline,
      generation: '',
    );
    final next = liveEntry(
      availability: SyncTvLiveStreamAvailability.live,
      generation: 'generation-2',
    );

    expect(
      playbackPlayerUpdateAction(
        previous: previous,
        next: next,
        hasController: true,
        controllerHasPlayed: true,
        isDrainingEndedLiveStream: true,
        samePlayerSource: true,
      ),
      PlaybackPlayerUpdateAction.reload,
    );
  });

  test('unchanged live generation keeps the active player', () {
    final previous = liveEntry(
      availability: SyncTvLiveStreamAvailability.live,
      generation: 'generation-1',
    );
    final next = liveEntry(
      availability: SyncTvLiveStreamAvailability.live,
      generation: 'generation-1',
    );

    expect(
      playbackPlayerUpdateAction(
        previous: previous,
        next: next,
        hasController: true,
        controllerHasPlayed: true,
        isDrainingEndedLiveStream: false,
        samePlayerSource: true,
      ),
      PlaybackPlayerUpdateAction.keep,
    );
  });

  test('a refreshed URL keeps a still-valid active source', () {
    final previous = RoomPlaybackEntry(
      id: 'med_vod',
      name: 'Video',
      url: 'https://example.test/old.m3u8',
      selectedPlaybackMode: 'direct',
    );
    final refreshed = previous.copyWith(
      url: 'https://example.test/refreshed.m3u8',
    );

    expect(
      shouldRetainActivePlaybackSource(
        previous: previous,
        next: refreshed,
        authoritativeSourceChanged: false,
        activeSourceCanContinue: true,
      ),
      isTrue,
    );
    expect(
      shouldRetainActivePlaybackSource(
        previous: previous,
        next: refreshed,
        authoritativeSourceChanged: true,
        activeSourceCanContinue: true,
      ),
      isFalse,
    );
    expect(
      shouldRetainActivePlaybackSource(
        previous: previous,
        next: refreshed,
        authoritativeSourceChanged: false,
        activeSourceCanContinue: false,
      ),
      isFalse,
    );
  });

  test('a playback route change activates the selected source', () {
    final direct = RoomPlaybackEntry(
      id: 'med_vod',
      name: 'Video',
      url: 'https://example.test/direct.m3u8',
      selectedPlaybackMode: 'direct',
    );
    final proxy = direct.copyWith(
      url: 'https://example.test/proxy.m3u8',
      selectedPlaybackMode: 'proxy',
    );

    expect(
      shouldRetainActivePlaybackSource(
        previous: direct,
        next: proxy,
        authoritativeSourceChanged: false,
        activeSourceCanContinue: true,
      ),
      isFalse,
    );
  });

  test('an offline snapshot for another media stops the active drain', () {
    final previous = liveEntry(
      availability: SyncTvLiveStreamAvailability.offline,
      generation: '',
    );
    final next = RoomPlaybackEntry(
      id: 'med_other',
      name: 'Other live',
      url: 'https://example.test/other-live.m3u8',
      live: true,
      liveStreamAvailability: SyncTvLiveStreamAvailability.offline,
    );

    expect(
      playbackPlayerUpdateAction(
        previous: previous,
        next: next,
        hasController: true,
        controllerHasPlayed: true,
        isDrainingEndedLiveStream: true,
        samePlayerSource: false,
      ),
      PlaybackPlayerUpdateAction.dispose,
    );
  });

  test('an authoritative empty source disposes the active player', () {
    final previous = RoomPlaybackEntry(
      id: 'med_vod',
      name: 'Video',
      url: 'https://example.test/video.mp4',
    );

    expect(
      playbackPlayerUpdateAction(
        previous: previous,
        next: null,
        hasController: true,
        controllerHasPlayed: true,
        isDrainingEndedLiveStream: false,
        samePlayerSource: false,
      ),
      PlaybackPlayerUpdateAction.dispose,
    );
  });
}
