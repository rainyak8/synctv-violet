@TestOn('browser')
library;

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/features/home/infrastructure/spotlight_frame_decoder.dart';
import 'package:web/web.dart' as web;

// Generated 16x16 VP9 WebM at 2 fps. Two seconds black, three red, two black.
const _clip =
    'GkXfo59ChoEBQveBAULygQRC84EIQoKEd2VibUKHgQJChYECGFOAZwEAAAAAAAMCEU2bdLpN'
    'u4tTq4QVSalmU6yBoU27i1OrhBZUrmtTrIHGTbuMU6uEElTDZ1OsggEiTbuMU6uEHFO7a1Os'
    'ggLs7AEAAAAAAABZAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAVSalmoCrX'
    'sYMPQkBNgIRMYXZmV0GETGF2ZkSJiEC7WAAAAAAAFlSua9euAQAAAAAAAE7XgQFzxYgAAAAA'
    'AAAAAZyBACK1nIN1bmSIgQCGhVZfVlA5g4EBI+ODhB3NZQDgkLCBELqBEJqBAlWwhFW5gQFV'
    '7oEA7AEAAAAAAAACAAASVMNn1HNz0WPAi2PFiAAAAAAAAAABZ8icRaOHRU5DT0RFUkSHj0xh'
    'dmMgbGlidnB4LXZwOWfIoUWjiERVUkFUSU9ORIeTMDA6MDA6MDcuMDAwMDAwMDAwAB9DtnVB'
    'I+eBAKO9gQAAgIJJg0IAAPAA9gY4JBwYSgAAIEAAIpv//5V29t/0rJIV6+83T8qAkchIzbj8'
    'ppDSUIBEwUeNuAQAAKOTgQH0AIYAQJKcSFAAAANwAABCQKOTgQPoAIYAQJKcQE7gAANwAABC'
    'QKOTgQXcAIYAQJKcSFAAAANwAABCQKOhgQfQAIYAQJLw4TUAAAxwAAABhv/4SP///Vmf////'
    'w3QAo5OBCcQAhgBAkpxIUAAAA3AAAEJAo5OBC7gAhgBAkpxATuAAA3AAAEJAo5OBDawAhgBA'
    'kpxIUAAAA3AAAEJAo5OBD6AAhgBAkpwsSiAAA3AAAEJAo5OBEZQAhgBAkpxIUAAAA3AAAEJA'
    'o5SBE4gAhgDAkpwsSiAAA3AAAE3IAB9DtnXD54IVfKOTgQAAAIYAQJKcSFAAAANwAABCQKOT'
    'gQH0AIYAQJKcOE1AAANwAABCQKOTgQPoAIYAQJKcSFAAAANwAABCQBxTu2uRu4+zgQC3iveB'
    'AfGCAXvwgQM=';

void main() {
  final bytes = base64Decode(_clip);

  test('a black opening can yield to a later frame in the same WebM', () async {
    var unusable = false;
    final frame = await decodeVideoStill(
      bytes,
      'video/webm',
      1,
      onUnusableSample: () => unusable = true,
    );
    expect(unusable, isFalse);
    expect((frame!.width, frame.height), (16, 16));
    expect(frame.rgba[0], greaterThan(200));
    expect(frame.rgba[1], lessThan(30));
    expect(frame.rgba[2], lessThan(30));
  });

  test('two black candidates leave the artwork empty', () async {
    var unusable = false;
    final frame = await decodeVideoStill(
      bytes,
      'video/webm',
      5.5,
      onUnusableSample: () => unusable = true,
    );
    expect(frame, isNull);
    expect(unusable, isTrue);
  });

  test('cancellation is not a permanent sample failure', () async {
    final abort = web.AbortController();
    var unusable = false;
    final pending = decodeVideoStill(
      bytes,
      'video/webm',
      1,
      signal: abort.signal,
      onUnusableSample: () => unusable = true,
    );
    abort.abort();
    expect(await pending, isNull);
    expect(unusable, isFalse);
  });
}
