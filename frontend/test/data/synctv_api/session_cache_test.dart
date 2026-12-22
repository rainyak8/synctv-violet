import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:synctv_app/data/synctv_api/synctv_account_service.dart';
import 'package:synctv_app/data/synctv_api/synctv_api_client.dart';
import 'package:synctv_app/data/synctv_api/synctv_memory_cache.dart';

void main() {
  const ttl = Duration(minutes: 2);
  late SyncTvSession session;
  late SyncTvApiClient api;
  late SyncTvMemoryCache cache;
  late int calls;
  late String profile;
  setUp(() {
    calls = 0;
    profile = 'first';
    session = SyncTvSession()..updateAccountTokens(accessToken: 'fixture');
    api = SyncTvApiClient(
      baseUrl: 'https://example.test',
      session: session,
      httpClient: MockClient((request) async {
        expect(request.url.path, '/api/user');
        calls++;
        return http.Response(
          jsonEncode({'id': profile}),
          200,
          headers: {'content-type': 'application/json'},
        );
      }),
    );
    cache = SyncTvMemoryCache.forApi(api);
  });
  tearDown(() => api.close());

  for (final injected in [false, true]) {
    test(
      'expiry and replacement never reuse a profile, injected=$injected',
      () async {
        final domain = SyncTvAccountDomainService(
          api: api,
          cache: injected ? cache : null,
        );
        expect((await domain.getMe()).id, 'first');
        session.updateAccountTokens(accessToken: 'renewed', isRefresh: true);
        expect((await domain.getMe()).id, 'first');
        expect(calls, 1);
        session.clear();
        await expectLater(domain.getMe(), throwsStateError);
        profile = 'second';
        session.updateAccountTokens(accessToken: 'replacement');
        expect((await domain.getMe()).id, 'second');
        expect(calls, 2);
        profile = 'third';
        session.updateAccountTokens(accessToken: 'other');
        expect((await domain.getMe()).id, 'third');
        expect(calls, 3);
      },
    );
  }

  test(
    'late room results and direct writes cannot reach the next account',
    () async {
      const key = 'account:rooms';
      final pending = Completer<String>();
      final beforeWrite = cache.guard();
      Future<String> oldRead() =>
          cache.get(key, ttl: ttl, loader: () => pending.future);
      final old = expectLater(
        oldRead(),
        throwsA(isA<SyncTvStaleSessionException>()),
      );
      final joined = expectLater(
        oldRead(),
        throwsA(isA<SyncTvStaleSessionException>()),
      );
      session.updateAccountTokens(accessToken: 'replacement');
      Future<String> read() =>
          cache.get(key, ttl: ttl, loader: () async => 'current');
      expect(await read(), 'current');
      expect(beforeWrite, throwsA(isA<SyncTvStaleSessionException>()));
      pending.complete('stale');
      await Future.wait([old, joined]);
      expect(await read(), 'current');
    },
  );

  test('guest switch and server change invalidate cached settings', () async {
    const key = 'room:A:settings';
    cache.put(key, 'previous', ttl: ttl);
    session.activateGuest(
      accessToken: 'fixture',
      roomId: 'room_A',
      displayName: 'Guest',
    );
    expect(
      await cache.get(key, ttl: ttl, loader: () async => 'guest'),
      'guest',
    );
    final check = cache.guard();
    api.baseUrl = 'https://other.invalid';
    expect(check, throwsA(isA<SyncTvStaleEndpointException>()));
    expect(
      await cache.get(key, ttl: ttl, loader: () async => 'new server'),
      'new server',
    );
  });
}
