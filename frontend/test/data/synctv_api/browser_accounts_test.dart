import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:synctv_app/contracts/account_models.dart';
import 'package:synctv_app/data/synctv_api/browser_accounts.dart';
import 'package:synctv_app/data/synctv_api/device_storage.dart';
import 'package:synctv_app/data/synctv_api/synctv_api_client.dart';
import 'package:synctv_app/data/synctv_api/synctv_auth_service.dart';
import 'package:synctv_app/data/synctv_api/synctv_session_store.dart';

const origin = 'https://example.test';

class _Memory implements DeviceStorage {
  String? stored;
  Future<void> _tail = Future.value();
  bool denyWrite = false;
  @override
  bool get supported => true;
  @override
  Future<T> exclusive<T>(Future<T> Function() run) {
    final pending = _tail.then((_) => run());
    _tail = pending.then<void>((_) {}, onError: (Object _) {});
    return pending;
  }

  @override
  Future<String?> read() async => stored;
  @override
  Future<void> clear() async => stored = null;
  @override
  Future<void> write(String value) async {
    if (denyWrite) throw StateError('storage denied');
    stored = value;
  }
}

http.Response _json(Map<String, dynamic> data, [int status = 200]) =>
    http.Response(
      jsonEncode(data),
      status,
      headers: {'content-type': 'application/json'},
    );

class _Browser {
  _Browser(this.db) {
    accounts = BrowserAccounts(db, session, origin);
    store = SyncTvSessionStore(session)..browserAccounts = accounts;
  }
  final _Memory db;
  final session = SyncTvSession();
  late final BrowserAccounts accounts;
  late final SyncTvSessionStore store;
  Future<void> open() async {
    await store.load();
    await store.forceSingleServer(origin);
    await accounts.restore();
  }

  Future<void> signIn(String name, {bool remember = true}) async {
    final api = SyncTvApiClient(
      baseUrl: origin,
      session: session,
      httpClient: MockClient(
        (req) async => _json({
          'accessToken': 'access-$name',
          'refreshToken': 'refresh-$name',
          'user': {'username': name, 'id': 'id-$name'},
        }),
      ),
    );
    final auth = SyncTvAuthDomainService(api: api, sessionStore: store);
    try {
      await BrowserAccounts.withChoice(remember, () async {
        await auth.loginWithDirectPassword(
          loginSessionId: 'test',
          password: 'sample',
        );
      });
    } finally {
      api.close();
    }
  }

  Future<void> park() async {
    await accounts.park();
    await store.persistSession();
  }

  Future<bool> resume(
    String name,
    Future<http.Response> Function(http.Request) request,
  ) => accounts.resume(
    name,
    () => SyncTvApiClient(
      baseUrl: origin,
      session: SyncTvSession(),
      httpClient: MockClient(request),
    ),
  );
}

void main() {
  late _Memory db;
  late _Browser browser;
  late List<String> paths;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = _Memory();
    paths = [];
    browser = _Browser(db);
    await browser.open();
  });

  Future<http.Response> serve(http.Request req) async {
    paths.add(req.url.path);
    if (req.url.path == '/api/auth/refresh') {
      final data = jsonDecode(req.body) as Map;
      final name = (data['refreshToken'] as String).split('-').last;
      return _json({
        'accessToken': 'new-$name',
        'refreshToken': 'rotated-$name',
      });
    }
    final name = req.headers['authorization']!.split('-').last;
    return _json({'username': name, 'id': 'id-$name'});
  }

  test('separate enrollments survive reload and each switch needs a server decision', () async {
    await browser.signIn('first');
    final next = _Browser(db);
    await next.open();
    expect(next.session.accessToken, 'access-first');
    expect(next.accounts.canSwitch, isTrue);
    await next.park();
    expect(next.session.identity, isA<AnonymousSessionIdentity>());
    expect(db.stored, isNot(contains('access-first')));
    final chooser = _Browser(db);
    await chooser.open();
    expect(chooser.session.hasAccessToken, isFalse);
    expect(await chooser.resume('second', serve), isFalse);
    expect(await _Browser(_Memory()).resume('first', serve), isFalse);
    expect(paths, isEmpty);
    await chooser.signIn('second');
    await chooser.park();
    for (final name in ['first', 'second', 'first']) {
      expect(await chooser.resume(' $name ', serve), isTrue);
      expect(chooser.session.accessToken, 'new-$name');
      expect(chooser.session.refreshToken, 'rotated-$name');
      await chooser.park();
    }
    expect(paths, [
      for (var i = 0; i < 3; i++) ...['/api/auth/refresh', '/api/user'],
    ]);
    final prefs = await SharedPreferences.getInstance();
    expect(
      prefs.getString(SyncTvSessionStore.serversKey),
      isNot(contains('refresh-')),
    );
  });

  test('logging out removes only the current enrollment, forgetting removes the others', () async {
    await browser.signIn('first');
    await browser.park();
    await browser.signIn('second');
    await browser.store.clearSessionAndPersist();
    expect(await browser.resume('second', serve), isFalse);
    expect(await browser.resume('first', serve), isTrue);
    await browser.park();
    await browser.accounts.forgetSaved();
    expect(db.stored, isNull);
    expect(await browser.resume('first', serve), isFalse);
  });

  for (final denied in [true, false]) {
    test(
      'opt-out or unavailable protected storage never spills credentials into preferences (denied=$denied)',
      () async {
        db.denyWrite = denied;
        await browser.signIn('one', remember: denied);
        expect(browser.session.hasAccessToken, isTrue);
        expect(browser.accounts.canSwitch, isFalse);
        browser.session.updateAccountTokens(
          accessToken: 'new-access',
          refreshToken: 'renewed',
          isRefresh: true,
        );
        await browser.store.persistSession();
        expect(db.stored, isNull);
        final reopened = _Browser(db);
        await reopened.open();
        expect(reopened.session.identity, isA<AnonymousSessionIdentity>());
        final prefs = await SharedPreferences.getInstance();
        final saved = prefs.getString(SyncTvSessionStore.serversKey);
        expect(saved, isNot(contains('renewed')));
        expect(saved, isNot(contains('new-access')));
      },
    );
  }

  test(
    'an unchecked verification removes an older saved login for that account',
    () async {
      await browser.signIn('one');
      await browser.park();
      await browser.signIn('one', remember: false);
      await browser.store.clearSessionAndPersist();
      expect(await browser.resume('one', serve), isFalse);
      expect(paths, isEmpty);
    },
  );

  test('MFA challenge does not create a trusted account', () async {
    final api = SyncTvApiClient(
      baseUrl: origin,
      session: browser.session,
      httpClient: MockClient(
        (_) async => _json({
          'mfa': {'required': true, 'sessionId': 'pending'},
        }),
      ),
    );
    addTearDown(api.close);
    final auth = SyncTvAuthDomainService(api: api, sessionStore: browser.store);
    final result = await BrowserAccounts.withChoice(
      true,
      () => auth.loginWithDirectPassword(
        loginSessionId: 'fixture',
        password: 'sample',
      ),
    );
    expect(result, isA<MfaRequired>());
    expect(db.stored, isNull);
    expect(browser.session.hasAccessToken, isFalse);
  });

  for (final reason in [
    'expired',
    'banned',
    'otherId',
    'otherName',
    'empty',
    'denied',
  ]) {
    test('never activate a rejected or changed identity: $reason', () async {
      await browser.signIn('alpha');
      await browser.park();
      final ok = await browser.resume('alpha', (request) async {
        if (request.url.path == '/api/auth/refresh') {
          if (reason == 'expired') return _json({}, 401);
          if (reason == 'empty') return _json({});
          return serve(request);
        }
        if (reason == 'denied') return _json({}, 403);
        return _json({
          'id': reason == 'otherId' ? 'id-b' : 'id-alpha',
          'username': reason == 'otherName' ? 'beta' : 'alpha',
          'isBanned': reason == 'banned',
        });
      });
      expect(ok, isFalse);
      expect(browser.session.hasAccessToken, isFalse);
      expect(browser.session.hasRefreshToken, isFalse);
      expect(db.stored, isNull);
    });
  }

  test('interrupted profile request preserves only the rolled credential and never activates', () async {
    await browser.signIn('first');
    await browser.park();
    expect(
      await browser.resume('first', (r) async {
        if (r.url.path == '/api/auth/refresh') return serve(r);
        return _json({}, 503);
      }),
      isFalse,
    );
    expect(browser.session.hasAccessToken, isFalse);
    expect(db.stored, contains('rotated-first'));
    expect(db.stored, isNot(contains('new-first')));
    expect(await browser.resume('first', serve), isTrue);
  });

  test('stale verification cannot replace a later login', () async {
    await browser.signIn('alpha');
    await browser.park();
    final entered = Completer<void>(), release = Completer<void>();
    final pending = browser.resume('alpha', (r) async {
      if (r.url.path == '/api/user') {
        entered.complete();
        await release.future;
      }
      return serve(r);
    });
    await entered.future;
    browser.session.updateAccountTokens(
      accessToken: 'other',
      refreshToken: 'other-refresh',
    );
    release.complete();
    await expectLater(pending, throwsA(isA<SyncTvStaleSessionException>()));
    expect(browser.session.accessToken, 'other');
    expect(browser.accounts.canSwitch, isFalse);
  });

  test('rotation in two tabs uses one request and a tab left behind cannot reclaim a switched account', () async {
    await browser.signIn('first');
    final other = _Browser(db);
    await other.open();
    int calls = 0;
    Future<bool> rotate(_Browser tab) =>
        tab.accounts.coordinateRefresh(() async {
          calls++;
          tab.session.updateAccountTokens(
            accessToken: 'next',
            refreshToken: 'rolled-first',
            isRefresh: true,
          );
          await tab.store.persistSession();
          return true;
        });
    expect(await Future.wait([rotate(browser), rotate(other)]), [true, true]);
    expect(calls, 1);
    expect(other.session.refreshToken, 'rolled-first');
    await other.park();
    expect(await rotate(browser), isFalse);
    await browser.store.clearSessionAndPersist();
    expect(await other.resume('first', serve), isTrue);
    expect(calls, 1);
  });

  test('damaged or different-origin storage cannot select a login', () async {
    await browser.signIn('first');
    await browser.park();
    db.stored = db.stored!.replaceFirst(origin, 'https://other.test');
    expect(await browser.resume('first', serve), isFalse);
    db.stored = 'broken';
    await browser.accounts.restore();
    expect(await browser.resume('first', serve), isFalse);
    expect(browser.session.hasAccessToken, isFalse);
    expect(paths, isEmpty);
  });
}
