import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import 'device_storage.dart';

DeviceStorage createDeviceStorage() => _WebDeviceStorage();

const _database = 'synctv.device';
const _store = 'records';
const _id = 'current';

extension type _Record._(JSObject _) implements JSObject {
  external factory _Record({
    required web.CryptoKey key,
    required JSUint8Array iv,
    required JSArrayBuffer ciphertext,
  });

  external web.CryptoKey get key;
  external JSUint8Array get iv;
  external JSArrayBuffer get ciphertext;
}

extension type _AesGcm._(JSObject _) implements JSObject {
  external factory _AesGcm({required String name, int length, JSUint8Array iv});
}

final class _WebDeviceStorage implements DeviceStorage {
  @override
  bool get supported {
    try {
      final window = web.window;
      if (!window.isSecureContext) return false;
      final origin = Uri.parse(window.location.origin);
      if (origin.scheme != 'https' &&
          !(origin.scheme == 'http' &&
              (origin.host == 'localhost' ||
                  origin.host == '127.0.0.1' ||
                  origin.host == '::1'))) {
        return false;
      }
      final crypto = window.crypto;
      return window.indexedDB['open'].isA<JSFunction>() &&
          window.navigator.locks['request'].isA<JSFunction>() &&
          crypto['getRandomValues'].isA<JSFunction>() &&
          crypto.subtle['generateKey'].isA<JSFunction>() &&
          crypto.subtle['encrypt'].isA<JSFunction>() &&
          crypto.subtle['decrypt'].isA<JSFunction>();
    } catch (_) {
      // Access to origin-bound APIs can be denied by browser policy.
      return false;
    }
  }

  void _requireSupport() {
    if (!supported) throw UnsupportedError('Device storage unavailable');
  }

  @override
  Future<T> exclusive<T>(Future<T> Function() run) async {
    _requireSupport();
    // The promise determines the lifetime of the origin-wide lock. Keep
    // arbitrary Dart return values and exceptions on the Dart side of interop.
    late T result;
    Object? failure;
    StackTrace? trace;
    Future<void> hold() async {
      try {
        result = await run();
      } catch (error, stack) {
        failure = error;
        trace = stack;
      }
    }

    // The browser invokes a JS callback outside the caller's Dart zone.
    final enter = Zone.current.bindCallback(hold);
    await web.window.navigator.locks
        .request(_database, ((web.Lock _) => enter().toJS).toJS)
        .toDart;
    if (failure != null) Error.throwWithStackTrace(failure!, trace!);
    return result;
  }

  @override
  Future<String?> read() async {
    final raw = await _transaction('readonly', (store) => store.get(_id.toJS));
    if (raw == null) return null;
    try {
      final record = raw as _Record;
      if (record.key.extractable || record.iv.toDart.length != 12) {
        throw const FormatException();
      }
      final plaintext = await web.window.crypto.subtle
          .decrypt(
            _AesGcm(name: 'AES-GCM', iv: record.iv),
            record.key,
            record.ciphertext,
          )
          .toDart;
      return utf8.decode((plaintext as JSArrayBuffer).toDart.asUint8List());
    } catch (_) {
      throw const FormatException('Invalid device storage record');
    }
  }

  @override
  Future<void> write(String value) async {
    _requireSupport();
    final crypto = web.window.crypto;
    // Generate a fresh non-exportable key for every replacement. Finish all
    // crypto before opening the transaction so it cannot auto-commit early.
    final key =
        await crypto.subtle
                .generateKey(
                  _AesGcm(name: 'AES-GCM', length: 256),
                  false,
                  ['encrypt'.toJS, 'decrypt'.toJS].toJS,
                )
                .toDart
            as web.CryptoKey;
    final iv = Uint8List(12).toJS;
    crypto.getRandomValues(iv);
    final ciphertext =
        await crypto.subtle
                .encrypt(
                  _AesGcm(name: 'AES-GCM', iv: iv),
                  key,
                  utf8.encode(value).toJS,
                )
                .toDart
            as JSArrayBuffer;
    final record = _Record(key: key, iv: iv, ciphertext: ciphertext);
    await _transaction('readwrite', (store) => store.put(record, _id.toJS));
  }

  @override
  Future<void> clear() async {
    // Key and ciphertext live in the same structured-clone record.
    await _transaction('readwrite', (store) => store.delete(_id.toJS));
  }

  Future<web.IDBDatabase> _open() {
    final ready = Completer<web.IDBDatabase>();
    final request = web.window.indexedDB.open(_database, 1);
    request.onupgradeneeded = ((web.Event _) {
      (request.result as web.IDBDatabase).createObjectStore(_store);
    }).toJS;
    request.onsuccess = ((web.Event _) {
      final db = request.result as web.IDBDatabase;
      if (ready.isCompleted) {
        db.close();
      } else {
        ready.complete(db);
      }
    }).toJS;
    void fail(web.Event _) {
      if (!ready.isCompleted) {
        ready.completeError(StateError('Cannot open device storage'));
      }
    }

    request.onerror = fail.toJS;
    request.onblocked = fail.toJS;
    return ready.future;
  }

  Future<JSAny?> _transaction(
    String mode,
    web.IDBRequest Function(web.IDBObjectStore) action,
  ) async {
    _requireSupport();
    final db = await _open();
    try {
      final done = Completer<JSAny?>();
      final transaction = db.transaction(_store.toJS, mode);
      final request = action(transaction.objectStore(_store));
      // Request success alone cannot guarantee that a write committed.
      transaction.oncomplete = ((web.Event _) {
        done.complete(request.result);
      }).toJS;
      transaction.onabort = ((web.Event _) {
        done.completeError(StateError('Device storage transaction aborted'));
      }).toJS;
      return await done.future;
    } finally {
      db.close();
    }
  }
}
