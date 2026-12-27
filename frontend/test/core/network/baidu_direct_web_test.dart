@TestOn('browser')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/core/network/baidu_direct_web.dart';
import 'package:web/web.dart' as web;

const _provider = '/api/playback-providers/room_2/alist/v-1/files';
const _query = '?sig=test%2Babc&uid=viewer&exp=2000000000';
const _original = '$_provider/direct/0$_query';
const _mkv = '$_provider/violet_mkv/0$_query';
const _download = 'https://d1.baidupcs.com/file?sign=file-only';

void main() {
  final origin = web.window.location.origin;
  final fetch = web.window.getProperty<JSFunction>('fetch'.toJS);
  final requests = <(String, web.RequestInit)>[];
  var body = '';
  var status = 200;
  var type = '';
  setUp(() {
    requests.clear();
    body = jsonEncode({'url': _download, 'format': 'mp4'});
    type = 'application/json; charset=utf-8';
    status = 200;
    web.window.setProperty(
      'fetch'.toJS,
      ((JSString url, web.RequestInit init) {
        requests.add((url.toDart, init));
        return Future.value(
          web.Response(
            status == 204 ? null : body.toJS,
            web.ResponseInit(
              status: status,
              headers: web.Headers()..set('content-type', type),
            ),
          ),
        ).toJS;
      }).toJS,
    );
  });
  tearDown(() => web.window.setProperty('fetch'.toJS, fetch));

  test('only sustained playback earns a bounded fresh signed lookup', () async {
    var now = DateTime.utc(2026);
    final session = BaiduDirectSession(now: () => now);
    addTearDown(session.dispose);
    void play() {
      session.beginPlayback(mkv: false);
      for (var i = 0; i <= 50; i++) {
        session.observePosition(Duration(milliseconds: 300000 + i * 100));
      }
    }

    play();
    expect(session.retryAfterError(), isTrue);
    expect(
      await lookupBaiduDirect('$origin$_original', session: session),
      isNotNull,
    );
    expect(requests.single.$1, '$origin$_original');
    play();
    expect(session.retryAfterError(), isFalse);
    now = now.add(const Duration(minutes: 2));
    play();
    expect(session.retryAfterError(), isTrue);
    session.beginPlayback(mkv: false);
    expect(session.retryAfterError(), isFalse);
  });

  test('metadata and large seeks do not hide repeated MKV failures', () async {
    final session = BaiduDirectSession();
    addTearDown(session.dispose);
    for (var i = 0; i < 2; i++) {
      session.beginPlayback(mkv: true);
      session.observePosition(Duration.zero);
      session.observePosition(const Duration(minutes: 5));
      session.observePosition(const Duration(minutes: 5, seconds: 1));
      expect(session.retryAfterError(), isFalse);
    }
    expect(await lookupBaiduDirect('$origin$_mkv', session: session), isNull);
    expect(requests, isEmpty);
    expect(
      await lookupBaiduDirect('$origin$_original', session: session),
      isNotNull,
    );
  });

  test(
    'cancel aborts the outstanding request and discards a late grant',
    () async {
      final session = BaiduDirectSession();
      addTearDown(session.dispose);
      final first = Completer<web.Response>();
      web.window.setProperty(
        'fetch'.toJS,
        ((JSString url, web.RequestInit init) {
          requests.add((url.toDart, init));
          return requests.length == 1
              ? first.future.toJS
              : Future.value(
                  web.Response(
                    body.toJS,
                    web.ResponseInit(
                      headers: web.Headers()..set('content-type', type),
                    ),
                  ),
                ).toJS;
        }).toJS,
      );
      final old = lookupBaiduDirect('$origin$_original', session: session);
      final signal = requests.single.$2.signal!;
      expect(signal.aborted, isFalse);
      final next = await lookupBaiduDirect(
        '$origin$_original',
        session: session,
      );
      expect(signal.aborted, isTrue);
      first.complete(
        web.Response(
          body.toJS,
          web.ResponseInit(headers: web.Headers()..set('content-type', type)),
        ),
      );
      expect(await old, isNull);
      expect(next?.format, 'mp4');
      session.recordFailure(mkv: false);
      // The cancelled probe did not count as a failure.
      expect(
        await lookupBaiduDirect('$origin$_original', session: session),
        isNotNull,
      );
    },
  );

  test('two failures skip probes only for this room and file kind', () async {
    var now = DateTime.utc(2026);
    final session = BaiduDirectSession(now: () => now);
    final other = BaiduDirectSession();
    addTearDown(session.dispose);
    addTearDown(other.dispose);
    final mp4 = '$origin$_original';
    final different = mp4.replaceFirst('v-1', 'v-2');
    session.recordFailure(mkv: false);
    expect(await lookupBaiduDirect(mp4, session: session), isNotNull);
    session.recordFailure(mkv: false);
    expect(await lookupBaiduDirect(different, session: session), isNull);
    expect(requests, hasLength(1));
    expect(await lookupBaiduDirect(different, session: other), isNotNull);
    body = jsonEncode({'url': _download, 'format': 'mkv'});
    expect(
      await lookupBaiduDirect(
        '$origin/api/violet-mkv/v1/master.m3u8$_mkv',
        session: session,
      ),
      isNotNull,
    );
    body = jsonEncode({'url': _download, 'format': 'mp4'});
    now = now.add(const Duration(minutes: 2));
    expect(await lookupBaiduDirect(different, session: session), isNotNull);
    session.recordFailure(mkv: false);
    session.recordSuccess(mkv: false);
    session.recordFailure(mkv: false);
    expect(await lookupBaiduDirect(mp4, session: session), isNotNull);
  });

  test(
    'a rejected download survives re-entry only for this viewer, room and kind',
    () async {
      var now = DateTime.utc(2026);
      BaiduDirectSession visit() {
        final session = BaiduDirectSession(now: () => now);
        addTearDown(session.dispose);
        return session;
      }

      final original = '$origin$_original';
      final first = visit();
      expect(await lookupBaiduDirect(original, session: first), isNotNull);
      first.recordFailure(mkv: false, denied: true);
      addTearDown(first.reset);
      final returned = visit();
      expect(
        await lookupBaiduDirect(
          original.replaceFirst('v-1', 'v-2'),
          session: returned,
        ),
        isNull,
      );
      expect(requests, hasLength(1));
      for (final url in [
        original.replaceFirst('viewer', 'other'),
        original.replaceFirst('room_2', 'room_3'),
      ]) {
        expect(await lookupBaiduDirect(url, session: visit()), isNotNull);
      }
      body = jsonEncode({'url': _download, 'format': 'mkv'});
      expect(
        await lookupBaiduDirect(
          '$origin/api/violet-mkv/v1/master.m3u8$_mkv',
          session: visit(),
        ),
        isNotNull,
      );
      body = jsonEncode({'url': _download, 'format': 'mp4'});
      expect(await lookupBaiduDirect(original, session: returned), isNull);
      now = now.add(const Duration(minutes: 2));
      expect(await lookupBaiduDirect(original, session: returned), isNotNull);
      expect(requests, hasLength(5));
    },
  );

  test(
    'only confirmed denials persist and manual or online retry clears the hint',
    () async {
      final original = '$origin$_original';
      final first = BaiduDirectSession();
      addTearDown(first.dispose);
      addTearDown(first.reset);
      expect(await lookupBaiduDirect(original, session: first), isNotNull);
      first.recordFailure(mkv: false);
      for (final manual in [true, false]) {
        final next = BaiduDirectSession();
        addTearDown(next.dispose);
        expect(await lookupBaiduDirect(original, session: next), isNotNull);
        next.recordFailure(mkv: false, denied: true);
        final restored = BaiduDirectSession();
        addTearDown(restored.dispose);
        expect(await lookupBaiduDirect(original, session: restored), isNull);
        if (manual) {
          restored.reset();
        } else {
          web.window.dispatchEvent(web.Event('online'));
        }
        expect(await lookupBaiduDirect(original, session: restored), isNotNull);
      }
    },
  );

  test(
    'manual reload or reconnect immediately allows another attempt',
    () async {
      final session = BaiduDirectSession();
      addTearDown(session.dispose);
      Future<Object?> probe() =>
          lookupBaiduDirect('$origin$_original', session: session);
      for (final manual in [true, false]) {
        status = 503;
        expect(await probe(), isNull);
        expect(await probe(), isNull);
        status = 200;
        expect(await probe(), isNull);
        if (manual) {
          session.reset();
        } else {
          web.window.dispatchEvent(web.Event('online'));
        }
        expect(await probe(), isNotNull);
      }
    },
  );

  test(
    'only the signed inner file path goes to the same-origin probe',
    () async {
      expect(
        (await lookupBaiduDirect('$origin$_original'))?.uri.toString(),
        _download,
      );
      expect(requests.single.$1, '$origin$_original');
      final init = requests.single.$2;
      expect(init.mode, 'same-origin');
      expect(init.redirect, 'error');
      expect(init.cache, 'no-store');
      expect(init.credentials, 'omit');
      expect(init.referrerPolicy, 'no-referrer');
      final headers = init.headers as web.Headers;
      expect(headers.get('X-Violet-Direct'), '1');
      expect(headers.get('Range'), 'bytes=0-0');
      expect(headers.has('Authorization'), isFalse);

      body = jsonEncode({'url': _download, 'format': 'mkv'});
      for (final name in ['master', 'external']) {
        final result = await lookupBaiduDirect(
          '$origin/api/violet-mkv/v1/$name.m3u8$_mkv',
        );
        expect(result?.format, 'mkv');
        expect(requests.last.$1, '$origin$_mkv');
      }
    },
  );

  test('unrelated, unsigned and foreign URLs never initiate a probe', () async {
    for (final source in [
      'https://other.invalid$_original',
      '$origin$_provider/direct/0',
      '$origin$_provider/direct/1$_query',
      '$origin$_mkv',
      '$origin/api/violet-mkv/v1/master.m3u8$_original',
      '$origin/api/violet-mkv/v1/video.m3u8$_mkv',
      '$origin$_original&next=bad',
      '$origin$_original#fragment',
    ]) {
      expect(await lookupBaiduDirect(source), isNull);
    }
    expect(requests, isEmpty);
  });

  test('refused, non-JSON, and unsafe responses retain the proxy', () async {
    Future<void> check() async {
      expect(await lookupBaiduDirect('$origin$_original'), isNull);
    }

    status = 204;
    await check();
    status = 206;
    await check();
    status = 200;
    type = 'video/mp4';
    await check();
    type = 'application/json';
    body = 'invalid';
    await check();
    body = jsonEncode({'url': _download, 'format': 'hls'});
    await check();
    for (final url in [
      'http://d1.baidupcs.com/file',
      'https://baidupcs.com.other.invalid/file',
      'https://user:password@d1.baidupcs.com/file',
      'https://d1.baidupcs.com:1234/file',
      'https://d1.baidupcs.com/file?access_token=example',
    ]) {
      body = jsonEncode({'url': url, 'format': 'mp4'});
      await check();
    }
  });
}
