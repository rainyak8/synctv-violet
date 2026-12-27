import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:synctv_app/contracts/account_models.dart';
import 'package:synctv_app/data/synctv_api/device_storage.dart';
import 'package:synctv_app/data/synctv_api/synctv_api_client.dart';
import 'package:synctv_app/src/generated/proto/client.pb.dart' as client;

/// Browser-only persistence for sessions issued after full authentication.
/// A name can select a saved login. Only the server can authorize it.
class BrowserAccounts {
  BrowserAccounts(this._storage, this._session, this._origin);

  final DeviceStorage _storage;
  final SyncTvSession _session;
  final String _origin;
  static final _choice = Object();
  static const _capacity = 4;

  // The choice follows the submitted operation even if its sheet is dismissed.
  static Future<T> withChoice<T>(bool trust, Future<T> Function() action) =>
      runZoned(action, zoneValues: {_choice: trust});

  String? _binding;
  int? _generation;
  bool get managesSession => _generation == _session.generation;
  bool get canSwitch => managesSession && _binding != null;

  Future<List<_SavedAccount>> _read() async {
    final raw = await _storage.read();
    if (raw == null) return [];
    final data = jsonDecode(raw) as Map<String, dynamic>;
    if (data['origin'] != _origin || data['version'] != 1) {
      throw const FormatException('Invalid device account scope');
    }
    final records = (data['accounts'] as List)
        .map((e) => _SavedAccount.fromJson(e as Map<String, dynamic>))
        .toList();
    if (records.length > _capacity ||
        records.where((e) => e.active).length > 1 ||
        records.map((e) => e.binding).toSet().length != records.length ||
        records.map((e) => e.userId).toSet().length != records.length ||
        records.map((e) => e.username).toSet().length != records.length) {
      throw const FormatException('Invalid device account list');
    }
    return records;
  }

  Future<void> _save(List<_SavedAccount> records) => records.isEmpty
      ? _storage.clear()
      : _storage.write(
          jsonEncode({
            'version': 1,
            'origin': _origin,
            'accounts': records.take(_capacity).map((e) => e.toJson()).toList(),
          }),
        );

  Future<void> restore() async {
    if (_session.identity is! AnonymousSessionIdentity) return;
    final expected = _session.generation;
    try {
      await _storage.exclusive(() async {
        final active = (await _read()).where((e) => e.active).firstOrNull;
        if (active == null || expected != _session.generation) return;
        _activate(active);
      });
    } catch (_) {
      // Private browsing, a cleared database or a missing key must not block startup.
    }
  }

  void _activate(_SavedAccount account) {
    _session.updateAccountTokens(
      accessToken: account.access,
      refreshToken: account.refresh,
    );
    _generation = _session.generation;
    _binding = account.binding;
  }

  Future<void> signedIn(String userId, String username) async {
    if (_session.identity is! AccountSessionIdentity) return;
    final generation = _session.generation;
    _generation = generation;
    _binding = null;
    final access = _session.accessToken;
    final refresh = _session.refreshToken;
    final trusted = Zone.current[_choice] == true;
    try {
      await _storage.exclusive(() async {
        final accounts = await _read();
        _session.ensureCurrent(generation);
        // An unchecked new login also forgets this account's previous enrollment.
        accounts.removeWhere(
          (e) => e.userId == userId || e.username == username,
        );
        final next = accounts.map((e) => e.parked()).toList();
        if (trusted &&
            access != null &&
            refresh != null &&
            userId.isNotEmpty &&
            username.trim().isNotEmpty) {
          next.insert(
            0,
            _SavedAccount(
              binding: _newBinding(),
              userId: userId,
              username: username,
              refresh: refresh,
              access: access,
            ),
          );
        }
        await _save(next);
        if (_session.generation != generation) {
          await _save(next.where((e) => !e.active).toList());
        }
        _session.ensureCurrent(generation);
        _binding = next.where((e) => e.active).firstOrNull?.binding;
      });
    } on SyncTvStaleSessionException {
      rethrow;
    } catch (_) {
      // No fallback to preferences. The login remains valid in this tab only.
      if (generation == _session.generation) _binding = null;
    }
  }

  Future<void> park() async {
    if (!canSwitch) throw StateError('Account cannot be saved on this device');
    final expected = _session.generation;
    final binding = _binding;
    await _storage.exclusive(() async {
      final accounts = await _read();
      _session.ensureCurrent(expected);
      if (!accounts.any((e) => e.active && e.binding == binding)) {
        throw const SyncTvStaleSessionException();
      }
      await _save(accounts.map((e) => e.parked()).toList());
      _session.ensureCurrent(expected);
      _binding = null;
      _generation = null;
      _session.clear();
    });
  }

  /// A candidate stays outside the live session until the standard refresh and
  /// current-profile calls both succeed. Never use a saved access token here.
  Future<bool> resume(
    String identifier,
    SyncTvApiClient Function() clientFactory,
  ) async {
    final name = identifier.trim();
    if (name.isEmpty || _session.identity is! AnonymousSessionIdentity) {
      return false;
    }
    final generation = _session.generation;
    try {
      return await _storage.exclusive(() async {
        final records = await _read();
        _session.ensureCurrent(generation);
        final saved = records
            .where((e) => !e.active && e.username == name)
            .firstOrNull;
        if (saved == null) return false;
        final candidate = clientFactory();
        try {
          if (candidate.baseUrl != _origin ||
              candidate.allowInsecureTls ||
              identical(candidate.session, _session) ||
              candidate.session.identity is! AnonymousSessionIdentity) {
            return false;
          }
          final tokens = await candidate.auth.refreshToken(
            client.RefreshTokenRequest(refreshToken: saved.refresh),
          );
          _session.ensureCurrent(generation);
          if (tokens.accessToken.isEmpty || tokens.refreshToken.isEmpty) {
            records.remove(saved);
            await _save(records);
            return false;
          }
          // Preserve the newly rotated credential if profile lookup is interrupted.
          final rotated = saved.rotate(tokens.accessToken, tokens.refreshToken);
          records[records.indexOf(saved)] = rotated.parked();
          await _save(records);
          _session.ensureCurrent(generation);
          final profile = await candidate.user.getProfile(
            client.GetProfileRequest(),
          );
          _session.ensureCurrent(generation);
          if (profile.id != saved.userId ||
              profile.username != name ||
              profile.isBanned) {
            records.removeWhere((e) => e.binding == saved.binding);
            await _save(records);
            return false;
          }
          final active = rotated.rebind(_newBinding());
          await _save([
            active,
            for (final e in records)
              if (e.binding != saved.binding) e.parked(),
          ]);
          if (generation != _session.generation) {
            await _save(records);
          }
          _session.ensureCurrent(generation);
          _activate(active);
          return true;
        } on SyncTvApiException catch (error) {
          if ([400, 401, 403, 404, 410].contains(error.statusCode)) {
            records.removeWhere((e) => e.binding == saved.binding);
            await _save(records);
          }
          return false;
        } finally {
          candidate.close();
        }
      });
    } on SyncTvStaleSessionException {
      rethrow;
    } catch (_) {
      return false;
    }
  }

  // Refresh credentials rotate once. A second tab must use the result of the
  // first tab's refresh instead of submitting the same credential again.
  Future<bool> coordinateRefresh(Future<bool> Function() rotate) async {
    if (!canSwitch) return rotate();
    final expected = _session.generation;
    final binding = _binding;
    return _storage.exclusive(() async {
      final records = await _read();
      _session.ensureCurrent(expected);
      final current = records
          .where((e) => e.binding == binding && e.active)
          .firstOrNull;
      if (current == null) return false;
      if (current.refresh != _session.refreshToken) {
        _session.updateAccountTokens(
          accessToken: current.access,
          refreshToken: current.refresh,
          isRefresh: true,
        );
        return true;
      }
      if (!await rotate()) return false;
      _session.ensureCurrent(expected);
      final access = _session.accessToken;
      final refresh = _session.refreshToken;
      if (access == null || refresh == null) return false;
      records[records.indexOf(current)] = current.rotate(access, refresh);
      await _save(records);
      _session.ensureCurrent(expected);
      return true;
    });
  }

  Future<void> forgetActive() async {
    final binding = _binding;
    _binding = null;
    _generation = null;
    if (binding == null) return;
    await _storage.exclusive(() async {
      final accounts = await _read();
      final before = accounts.length;
      accounts.removeWhere((e) => e.active && e.binding == binding);
      if (before != accounts.length) await _save(accounts);
    });
  }

  Future<void> forgetSaved() => _storage.exclusive(() async {
    final accounts = await _read();
    await _save(accounts.where((e) => e.active).toList());
  });

  static String _newBinding() {
    final rng = Random.secure();
    return base64UrlEncode(List.generate(16, (_) => rng.nextInt(256)));
  }
}

class _SavedAccount {
  const _SavedAccount({
    required this.userId,
    required this.username,
    required this.binding,
    required this.refresh,
    this.access,
  });

  final String userId, username, binding, refresh;
  final String? access;
  bool get active => access != null;

  _SavedAccount parked() => _SavedAccount(
    userId: userId,
    username: username,
    binding: binding,
    refresh: refresh,
  );
  _SavedAccount rotate(String access, String refresh) => _SavedAccount(
    userId: userId,
    username: username,
    binding: binding,
    refresh: refresh,
    access: access,
  );
  _SavedAccount rebind(String binding) => _SavedAccount(
    userId: userId,
    username: username,
    binding: binding,
    refresh: refresh,
    access: access,
  );
  Map<String, String> toJson() => {
    'id': userId,
    'name': username,
    'binding': binding,
    'refresh': refresh,
    'access': ?access,
  };
  factory _SavedAccount.fromJson(Map<String, dynamic> data) {
    final saved = _SavedAccount(
      userId: data['id'] as String,
      username: data['name'] as String,
      binding: data['binding'] as String,
      refresh: data['refresh'] as String,
      access: data['access'] as String?,
    );
    if ([
      saved.userId,
      saved.username,
      saved.binding,
      saved.refresh,
      ?saved.access,
    ].any((s) => s.trim().isEmpty)) {
      throw const FormatException('Invalid device account');
    }
    return saved;
  }
}
