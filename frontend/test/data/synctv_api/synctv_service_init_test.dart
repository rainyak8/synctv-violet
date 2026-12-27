@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:synctv_app/core/time/synced_clock.dart';
import 'package:synctv_app/data/synctv_api/synctv_service.dart';

void main() {
  setUpAll(() async {
    SharedPreferences.setMockInitialValues({});
    await SyncTvService.init();
  });

  tearDown(SyncedClock.reset);

  void syncClock() {
    SyncedClock.updateFromServerTime(
      clientSentAtNanos: 1000000,
      clientReceivedAtNanos: 2000000,
      serverReceivedAtNanos: 3000000,
      serverSentAtNanos: 3000000,
    );
  }

  Future<HttpServer> serve(Future<void> Function(HttpRequest) handle) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final subscription = server.listen(handle);
    addTearDown(() async {
      await subscription.cancel();
      await server.close(force: true);
    });
    await SyncTvService.setBaseUrl('http://127.0.0.1:${server.port}');
    return server;
  }

  Future<void> reply(HttpRequest request, String name) async {
    request.response.headers.contentType = ContentType.json;
    request.response.write(jsonEncode({'serverId': name, 'serverName': name}));
    await request.response.close();
  }

  Future<void> replyTime(HttpRequest request) async {
    final sent = request.uri.queryParameters['clientSentAtNanos']!;
    request.response.headers.contentType = ContentType.json;
    request.response.write(
      jsonEncode({
        'clientSentAtNanos': sent,
        'serverReceivedAtNanos': sent,
        'serverSentAtNanos': sent,
      }),
    );
    await request.response.close();
  }

  test('repeated startup preserves cached server metadata', () async {
    var requests = 0;
    await serve((request) async {
      requests++;
      await reply(request, 'first');
    });
    final original = await SyncTvService.getServerInfo();
    await Future.wait([SyncTvService.init(), SyncTvService.init()]);
    final cached = await SyncTvService.getServerInfo();
    expect(cached, same(original));
    expect(requests, 1);
  });

  for (final delta in [-60000000000, 1]) {
    for (final previous in [false, true]) {
      test(
        'mismatched time reply ($delta) preserves calibration: $previous',
        () async {
          await serve((request) async {
            final sent = int.parse(
              request.uri.queryParameters['clientSentAtNanos']!,
            );
            request.response.headers.contentType = ContentType.json;
            request.response.write(
              jsonEncode({
                'clientSentAtNanos': '${sent + delta}',
                'serverReceivedAtNanos': '$sent',
                'serverSentAtNanos': '$sent',
              }),
            );
            await request.response.close();
          });
          if (previous) syncClock();
          final syncedAt = SyncedClock.syncedAt;
          final latency = SyncedClock.estimatedLatency;
          await SyncTvService.syncServerTime(refresh: true);
          expect(SyncedClock.isSynced, previous);
          expect(SyncedClock.syncedAt, syncedAt);
          expect(SyncedClock.estimatedLatency, latency);
        },
      );
    }
  }

  test('matching time reply still calibrates through real HTTP', () async {
    await serve(replyTime);
    await SyncTvService.syncServerTime(refresh: true);
    expect(SyncedClock.isSynced, isTrue);
    expect(SyncedClock.estimatedLatency, isNotNull);
  });

  test('app and room can share the initial clock request', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    var requests = 0;
    await serve((request) async {
      requests++;
      if (!started.isCompleted) started.complete();
      await release.future;
      await replyTime(request);
    });
    final app = SyncTvService.syncServerTime();
    await started.future;
    final room = SyncTvService.syncServerTime();
    release.complete();
    await Future.wait([app, room]);
    expect(requests, 1);
    expect(SyncedClock.isSynced, isTrue);
    await SyncTvService.syncServerTime(refresh: true);
    expect(requests, 2);
  });

  test(
    'a previous endpoint cannot replace live transport capabilities',
    () async {
      final started = Completer<void>();
      final release = Completer<void>();
      await serve((request) async {
        started.complete();
        await release.future;
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'serverName': 'previous',
            'serverId': 'previous',
            'transports': [
              {'kind': 1, 'path': '/ws/rooms/{roomId}'},
            ],
          }),
        );
        await request.response.close();
      });
      // The VM closes open connections on a server switch. A transport that
      // has already buffered the old response can still deliver it instead.
      final stale = SyncTvService.getServerInfo().then<void>(
        (info) => expect(info.serverName, 'previous'),
        onError: (Object e) => expect(e, isA<ClientException>()),
      );
      await started.future;
      await serve((request) => reply(request, 'current'));
      await SyncTvService.getServerInfo();
      expect(SyncTvService.cachedRealtimeTransports, isEmpty);
      release.complete();
      await stale;
      expect(SyncTvService.cachedRealtimeTransports, isEmpty);
    },
  );

  test('a failed refresh preserves calibration until a good reply', () async {
    var available = false;
    await serve((request) async {
      if (available) return replyTime(request);
      request.response.statusCode = HttpStatus.serviceUnavailable;
      await request.response.close();
    });
    await SyncTvService.syncServerTime(refresh: true);
    expect(SyncedClock.isSynced, isFalse);
    syncClock();
    final previous = SyncedClock.syncedAt;
    await SyncTvService.syncServerTime(refresh: true);
    expect(SyncedClock.syncedAt, previous);
    available = true;
    await SyncTvService.syncServerTime(refresh: true);
    expect(SyncedClock.syncedAt, isNotNull);
    expect(SyncedClock.syncedAt, isNot(previous));
  });

  test('a timeout leaves the most recent good calibration in place', () async {
    final release = Completer<void>();
    final replied = Completer<void>();
    await serve((request) async {
      await release.future;
      await replyTime(request);
      replied.complete();
    });
    syncClock();
    final previous = SyncedClock.syncedAt;
    await SyncTvService.syncServerTime(refresh: true);
    expect(SyncedClock.syncedAt, previous);
    release.complete();
    await replied.future;
    expect(SyncedClock.syncedAt, previous);
  });

  test('a slow first response permits a fast retry without refresh', () async {
    var requests = 0;
    await serve((request) async {
      if (++requests == 1) {
        await Future<void>.delayed(const Duration(milliseconds: 1100));
      }
      await replyTime(request);
    });
    await SyncTvService.syncServerTime();
    expect(SyncedClock.isSynced, isFalse);
    await SyncTvService.syncServerTime();
    expect(SyncedClock.isSynced, isTrue);
    expect(requests, 2);
  });

  for (final switchServer in [false, true]) {
    test(
      'switching ${switchServer ? "servers" : "accounts"} drops stale time replies',
      () async {
        final started = Completer<void>();
        final release = Completer<void>();
        var accounts = 0;
        await serve((request) async {
          if (request.uri.path == '/api/auth/direct-password/login') {
            await request.drain<void>();
            request.response.headers.contentType = ContentType.json;
            request.response.write(
              jsonEncode({'accessToken': 'fixture-${++accounts}'}),
            );
            await request.response.close();
            return;
          }
          started.complete();
          await release.future;
          await replyTime(request);
        });
        Future<void> signIn() async {
          await SyncTvService.loginWithDirectPassword(
            loginSessionId: 'fixture',
            password: 'fixture',
          );
        }

        if (!switchServer) await signIn();
        syncClock();
        final pending = SyncTvService.syncServerTime(refresh: true);
        await started.future;
        if (switchServer) {
          await serve(replyTime);
        } else {
          await signIn();
          expect(accounts, 2);
        }
        expect(SyncedClock.isSynced, isFalse);
        release.complete();
        await pending;
        expect(SyncedClock.isSynced, isFalse);
      },
    );
  }

  test('repeated startup preserves an in-flight metadata request', () async {
    final started = Completer<void>();
    final release = Completer<void>();
    var requests = 0;
    await serve((request) async {
      requests++;
      if (!started.isCompleted) started.complete();
      await release.future;
      await reply(request, 'pending');
    });
    final first = SyncTvService.getServerInfo();
    await started.future;
    await SyncTvService.init();
    final second = SyncTvService.getServerInfo();
    release.complete();
    final results = await Future.wait([first, second]);
    expect(results.last, same(results.first));
    expect(requests, 1);
  });

  test('repeated startup preserves synchronized server time', () async {
    syncClock();
    final syncedAt = SyncedClock.syncedAt;
    await Future.wait([SyncTvService.init(), SyncTvService.init()]);
    expect(SyncedClock.isSynced, isTrue);
    expect(SyncedClock.syncedAt, syncedAt);
  });

  test('explicit server selection still replaces metadata and time', () async {
    await serve((request) => reply(request, 'first'));
    expect((await SyncTvService.getServerInfo()).serverName, 'first');
    syncClock();
    await serve((request) => reply(request, 'second'));
    expect(SyncedClock.isSynced, isFalse);
    await SyncTvService.init();
    expect((await SyncTvService.getServerInfo()).serverName, 'second');
  });
}
