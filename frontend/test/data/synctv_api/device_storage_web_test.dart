@TestOn('browser')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/data/synctv_api/device_storage_web.dart';
import 'package:web/web.dart' as web;

const _database = 'synctv.device';

@JS('Object.keys')
external JSArray<JSString> _keys(JSObject value);

Future<JSAny?> _request(web.IDBRequest request) {
  final result = Completer<JSAny?>();
  request.onsuccess = ((web.Event _) => result.complete(request.result)).toJS;
  request.onerror = ((web.Event _) {
    result.completeError(StateError('Test database request failed'));
  }).toJS;
  return result.future;
}

Future<List<JSObject>> _records() async {
  final db =
      await _request(web.window.indexedDB.open(_database)) as web.IDBDatabase;
  try {
    expect(db.objectStoreNames.length, 1);
    final store = db.transaction('records'.toJS).objectStore('records');
    final all = await _request(store.getAll()) as JSArray<JSObject>;
    return all.toDart;
  } finally {
    db.close();
  }
}

void main() {
  final storage = createDeviceStorage();
  setUp(() async {
    expect(Uri.base.host, isIn(['localhost', '127.0.0.1', '::1']));
    expect(storage.supported, isTrue);
    await storage.exclusive(storage.clear);
  });
  tearDown(() async {
    if (['localhost', '127.0.0.1', '::1'].contains(Uri.base.host)) {
      await storage.exclusive(storage.clear);
    }
  });

  test('missing Web Locks disables storage without a fallback', () async {
    final locks = web.window.navigator.locks;
    locks['request'] = null;
    try {
      expect(storage.supported, isFalse);
      await expectLater(
        storage.exclusive(storage.read),
        throwsUnsupportedError,
      );
      await expectLater(storage.write('temporary'), throwsUnsupportedError);
    } finally {
      locks.delete('request'.toJS);
    }
    expect(await storage.exclusive(storage.read), isNull);
  });

  test('reopen, replace and remove the single encrypted record', () async {
    expect(await storage.exclusive(storage.read), isNull);
    final value = '测试 🎬 ${Random.secure().nextInt(1 << 30)}';
    await storage.exclusive(() => storage.write(value));
    final reopened = createDeviceStorage();
    expect(await reopened.exclusive(reopened.read), value);
    final first = (await _records()).single;
    expect(
      _keys(first).toDart.map((key) => key.toDart),
      unorderedEquals(['key', 'iv', 'ciphertext']),
    );
    final key = first['key'] as web.CryptoKey;
    expect(key.extractable, isFalse);
    expect(key.type, 'secret');
    expect((key.algorithm['name'] as JSString).toDart, 'AES-GCM');
    final iv = (first['iv'] as JSUint8Array).toDart;
    expect(iv, hasLength(12));
    final encrypted = (first['ciphertext'] as JSArrayBuffer).toDart;
    expect(encrypted.lengthInBytes, utf8.encode(value).length + 16);

    await reopened.exclusive(() => reopened.write(value));
    final next = (await _records()).single;
    expect((next['iv'] as JSUint8Array).toDart, isNot(orderedEquals(iv)));
    expect(
      (next['ciphertext'] as JSArrayBuffer).toDart.asUint8List(),
      isNot(orderedEquals(encrypted.asUint8List())),
    );
    await storage.exclusive(() => storage.write(''));
    expect(await reopened.exclusive(reopened.read), '');

    await reopened.exclusive(reopened.clear);
    expect(await storage.exclusive(storage.read), isNull);
    expect(await _records(), isEmpty);
  });

  test(
    'Web Locks serialize asynchronous updates from separate instances',
    () async {
      final counts = await Future.wait(
        List.generate(8, (_) {
          final other = createDeviceStorage();
          return other.exclusive(() async {
            final current = int.parse(await other.read() ?? '0');
            await Future<void>.delayed(Duration.zero);
            await other.write('${current + 1}');
            return current;
          });
        }),
      );
      expect(counts, unorderedEquals(List.generate(8, (index) => index)));
      expect(await storage.exclusive(storage.read), '8');
      await storage.exclusive(() async {
        final snapshot = await web.window.navigator.locks.query().toDart;
        expect(
          snapshot.held.toDart.any(
            (lock) => lock.name == _database && lock.mode == 'exclusive',
          ),
          isTrue,
        );
      });
    },
  );

  test(
    'a failed action releases its lock and preserves the Dart error',
    () async {
      final failure = StateError('synthetic failure');
      await expectLater(
        storage.exclusive<void>(() async {
          await storage.write('temporary');
          throw failure;
        }),
        throwsA(same(failure)),
      );
      final other = createDeviceStorage();
      final value = await other.exclusive(() async {
        final previous = await other.read();
        await other.clear();
        return (previous, await other.read());
      });
      expect(value, ('temporary', null));
    },
  );
}
