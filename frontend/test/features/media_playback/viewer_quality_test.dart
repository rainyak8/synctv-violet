import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/core/network/signed_open_list_file.dart';
import 'package:synctv_app/features/media_playback/viewer_quality.dart';
import 'package:synctv_app/features/room/presentation/models/playback_player_update.dart';

const _origin = 'https://room.example:9443';
const _files = '/api/playback-providers/room_2/alist/v-1/files';
const _signed = '?sig=demo%2Btest%3D&uid=user%2F1&exp=2000000000';
const _mp4 = '$_origin$_files/direct/0$_signed';
const _gateway = '$_origin/api/violet-mkv/v1';
const _innerMkv = '$_files/violet_mkv/0$_signed';

SyncTvPlaybackStatus _room({
  String url = _mp4,
  String format = 'mp4',
  String id = 'med_film',
  bool live = false,
  int index = 0,
}) => SyncTvPlaybackStatus(
  entry: RoomPlaybackEntry(
    id: id,
    name: 'Film',
    url: url,
    type: format,
    live: live,
    selectedPlaybackUrlIndex: index,
  ),
  currentTime: 302.75,
  playbackRate: 1.5,
  generatedAtMillis: 10000,
  playingMediaId: id,
);

bool _bind(
  ViewerQualitySession session,
  SyncTvPlaybackStatus? previous,
  SyncTvPlaybackStatus next,
) => session.update(
  previous: previous,
  next: next,
  file: SignedOpenListFile.parse(next.entry?.url ?? '', origin: _origin),
);

void main() {
  test(
    'local original preserves MKV subtitles and never wraps direct files',
    () {
      final session = ViewerQualitySession();
      _bind(session, null, _room());
      expect(session.select(ViewerQuality.browserOriginal), isFalse);
      expect(session.renditionUrl, isNull);
      for (final kind in ['master', 'external']) {
        final status = _room(
          url: '$_gateway/$kind.m3u8$_innerMkv',
          format: 'hls',
        );
        _bind(session, null, status);
        expect(session.select(ViewerQuality.browserOriginal), isTrue);
        expect(session.renditionUrl, '$_gateway/hevc-$kind.m3u8$_innerMkv');
        expect(session.fallback(StateError('decoder')), isTrue);
        expect(session.selected, ViewerQuality.original);
        expect(session.renditionUrl, isNull);
      }
    },
  );

  for (final (format, url, inner) in [
    ('mp4', _mp4, '$_files/direct/0$_signed'),
    ('M4V', _mp4, '$_files/direct/0$_signed'),
    for (final manifest in ['master', 'external'])
      ('hls', '$_gateway/$manifest.m3u8$_innerMkv', _innerMkv),
  ]) {
    test(
      '$format ${url.contains('external') ? 'external' : 'default'} uses the signed file verbatim',
      () {
        final status = _room(url: url, format: format);
        final first = ViewerQualitySession();
        final second = ViewerQualitySession();
        _bind(first, null, status);
        _bind(second, null, status);
        expect(first.selected, ViewerQuality.original);
        expect(first.renditionUrl, isNull);
        for (final (quality, name) in [
          (ViewerQuality.adaptive, 'adaptive'),
          (ViewerQuality.smooth, 'smooth'),
          (ViewerQuality.hd, 'hd'),
        ]) {
          expect(first.select(quality), isTrue);
          expect(first.select(quality), isFalse);
          final prefix = url.contains('/master.m3u8/') ? 'text-' : '';
          expect(first.renditionUrl, '$_gateway/$prefix$name.m3u8$inner');
          expect(status.entry!.url, url);
          expect(second.selected, ViewerQuality.original);
          expect(second.renditionUrl, isNull);
        }
        expect(first.select(ViewerQuality.original), isTrue);
        expect(first.renditionUrl, isNull);
      },
    );
  }

  test(
    'rejects unsafe sources, recursive manifests, other formats and live media',
    () {
      for (final status in [
        for (final url in [
          'https://d.baidupcs.com/file?sign=private',
          'https://d.baidupcs.com$_files/direct/0$_signed',
          'https://room.example$_files/direct/0$_signed',
          '$_origin@foreign.example$_files/direct/0$_signed',
          '$_origin$_files/direct/0',
          '$_origin$_files/direct/1$_signed',
          '$_origin$_innerMkv',
          '$_gateway/master.m3u8$_files/direct/0$_signed',
          '$_gateway/smooth.m3u8$_innerMkv',
          '$_gateway/adaptive.m3u8$_files/direct/0$_signed',
          '$_mp4&url=redirect',
          '$_mp4#fragment',
          _mp4.replaceFirst('v-1', '..'),
          _mp4.replaceFirst('%2B', '%xx'),
          _mp4.replaceFirst('alist', 'other'),
        ])
          _room(url: url),
        _room(format: 'webm'),
        _room(format: 'hls'),
        _room(live: true),
        SyncTvPlaybackStatus(),
      ]) {
        final session = ViewerQualitySession();
        _bind(session, null, status);
        expect(session.selected, isNull);
        expect(session.select(ViewerQuality.hd), isFalse);
        expect(session.renditionUrl, isNull);
      }
    },
  );

  test('a fresh signature and timing pushes preserve choice and the 1.5x room clock', () {
    final session = ViewerQualitySession();
    final paused = _room();
    _bind(session, null, paused);
    session.select(ViewerQuality.adaptive);
    final playing = _room(url: _mp4.replaceFirst('demo', 'renewed'))
        .copyWith(isPlaying: true);
    expect(_bind(session, paused, playing), isFalse);
    expect(session.renditionUrl, contains('adaptive.m3u8'));
    expect(
      session.renditionUrl,
      endsWith(_signed.replaceFirst('demo', 'renewed')),
    );
    final now = DateTime.fromMillisecondsSinceEpoch(12000);
    expect(webVideoStartPosition(paused, now, progressive: true), 302.75);
    expect(webVideoStartPosition(playing, now, progressive: true), 305.75);
  });

  test(
    'replace, stop, route change and losing access invalidate the rendition',
    () {
      for (final replacement in [
        _room(id: 'med_next'),
        _room(url: _mp4.replaceFirst('uid=user', 'uid=other')),
        _room(url: _mp4.replaceFirst('v-1', 'v-2')),
        _room().copyWith(targetHash: 'other'),
        _room(index: 1),
        _room(url: ''),
        _room(url: 'https://d.baidupcs.com/download'),
        _room(live: true),
        SyncTvPlaybackStatus(),
      ]) {
        final session = ViewerQualitySession();
        final first = _room();
        _bind(session, null, first);
        session.select(ViewerQuality.smooth);
        expect(_bind(session, first, replacement), isTrue);
        expect(session.renditionUrl, isNull);
        expect(session.usingRendition, isFalse);
        expect(session.fallback('late error'), isFalse);
      }
    },
  );

  test(
    'a failed quality returns to original once and remains there on pushes',
    () {
      final status = _room();
      final session = ViewerQualitySession();
      _bind(session, null, status);
      session.select(ViewerQuality.hd);
      expect(session.fallback('http 503'), isTrue);
      expect(session.fallback('second error'), isFalse);
      _bind(session, status, status.copyWith(currentTime: 500));
      expect(session.selected, ViewerQuality.original);
      expect(session.renditionUrl, isNull);
      expect(session.select(ViewerQuality.smooth), isTrue);
    },
  );

  test('rejected grants and room closure never reopen the file', () {
    for (final code in [401, 403, 410]) {
      final session = ViewerQualitySession();
      _bind(session, null, _room());
      session.select(ViewerQuality.hd);
      expect(
        session.fallback(
          PlatformException(
            code: 'hls_engine_error',
            message: 'networkError: manifestLoadError: http $code',
          ),
        ),
        isFalse,
      );
      expect(session.renditionUrl, isNull);
      expect(session.selected, isNull);
      expect(session.select(ViewerQuality.adaptive), isFalse);
      _bind(session, null, _room());
      session.clear();
      expect(session.select(ViewerQuality.hd), isFalse);
    }
  });
}
