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

// Generated 16x16 VP9 WebM at 2 fps. Two seconds entirely black.
const _black =
    'GkXfo59ChoEBQveBAULygQRC84EIQoKEd2VibUKHgQJChYECGFOAZwEAAAAAAAIYEU2bdLpN'
    'u4tTq4QVSalmU6yBoU27i1OrhBZUrmtTrIHGTbuMU6uEElTDZ1OsggEiTbuMU6uEHFO7a1Os'
    'ggIC7AEAAAAAAABZAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAVSalmoCrX'
    'sYMPQkBNgIRMYXZmV0GETGF2ZkSJiECfQAAAAAAAFlSua9euAQAAAAAAAE7XgQFzxYgAAAAA'
    'AAAAAZyBACK1nIN1bmSIgQCGhVZfVlA5g4EBI+ODhB3NZQDgkLCBELqBEJqBAlWwhFW5gQFV'
    '7oEA7AEAAAAAAAACAAASVMNn1HNz0WPAi2PFiAAAAAAAAAABZ8icRaOHRU5DT0RFUkSHj0xh'
    'dmMgbGlidnB4LXZwOWfIoUWjiERVUkFUSU9ORIeTMDA6MDA6MDIuMDAwMDAwMDAwAB9DtnVA'
    'geeBAKO9gQAAgIJJg0IAAPAA9gY4JBwYSgAAIEAAIpv//5V29t/0rJIV6+83T8qAkchIzbj8'
    'ppDSUIBEwUeNuAQAAKOTgQH0AIYAQJKcSFAAAANwAABCQKOTgQPoAIYAQJKcQE7gAANwAABC'
    'QKOTgQXcAIYAQJKcSFAAAANwAABCQBxTu2uRu4+zgQC3iveBAfGCAXvwgQM=';

// Generated 16x16 VP9: black 4 s, red 4 s, black 4 s, two fps.
const _middle =
    'GkXfo59ChoEBQveBAULygQRC84EIQoKEd2VibUKHgQJChYECGFOAZwEAAAAAAAZvEU2bdLpN'
    'u4tTq4QVSalmU6yBoU27i1OrhBZUrmtTrIHYTbuMU6uEElTDZ1OsggE0TbuMU6uEHFO7a1Os'
    'ggX87AEAAAAAAABZAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA'
    'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAVSalmsirX'
    'sYMPQkBNgI1MYXZmNjMuMTYuMTAwV0GNTGF2ZjYzLjE2LjEwMESJiEDHcAAAAAAAFlSua9eu'
    'AQAAAAAAAE7XgQFzxYjR2uqf9BrznJyBACK1nIN1bmSIgQCGhVZfVlA5g4EBI+ODhB3NZQDg'
    'kLCBELqBEJqBAlWwhFW5gQFV7oEA7AEAAAAAAAACAAASVMNnQIBzc6BjwIBnyJpFo4dFTkNP'
    'REVSRIeNTGF2ZjYzLjE2LjEwMHNz2mPAi2PFiNHa6p/0GvOcZ8ilRaOHRU5DT0RFUkSHmExh'
    'dmM2My4yNC4xMDAgbGlidnB4LXZwOWfIoUWjiERVUkFUSU9ORIeTMDA6MDA6MTIuMDAwMDAw'
    'MDAwAB9DtnVCAueBAKOzgQAAgIJJg0IAAPAA9gA4JBwYAAAAIAAAIpv///2v8H///9r/B///'
    '/a/wf///2v8AAAAAo5KBAfQAhgBAkpwAQAAAAgAAQkCjkoED6ACGAECSnABAAAACAABCQKOS'
    'gQXcAIYAQJKcAEAAAAIAAEJAo7OBB9CAgkmDQgAA8AD2ADgkHBgAAAAgAAAim////a/wf///'
    '2v8H///9r/B////a/wAAAACjQLOBCcQAhACASU6AIAAAAQAAABk////9zJn////9zJn////9'
    'zJn////9zJn////9zJn///9zJn///9zJn///9zJn////9zJn///9zJn///9zJn///9zJn///'
    '/9zJn///9zJn///9zJn///9zJn/////+z8n/////s/J/////7Pyf///+z8n//////tkYP///'
    '//2yMH/////7ZGD////9sjAAAIYAQJKcAEAAAAIAAEJAwZ0OwaOSgQu4AIYAQJKcAEAAAAIA'
    'AEJAo5KBDawAhgBAkpwAQAAAAgAAQkCjvoEPoICCSYNCAADwAPYAOCQcGAAAACAAACKb///4'
    '6zf///jrN///+Os3///46zACo////s/IcP////bIwAAAo6WBEZQAhACASU6AIAAAAQAAAEJA'
    'hgBAkpwAQAAAAgAAQkDBDw7Bo5KBE4gAhgBAkpwAQAAAAgAAQkAfQ7Z1QgPnghV8o5KBAAAA'
    'hgBAkpwAQAAAAgAAQkCjvoEB9ICCSYNCAADwAPYAOCQcGAAAACAAACKb///46zf///jrN///'
    '+Os3///46zACo////s/IcP////bIwAAAo0CzgQPoAIQAgElOgCAAAAEAAAAZP////c3d////'
    '/c3d/////c3d/////c3d/////c3d////c3d////c3d////c3d/////c3d////c3d////c3d/'
    '///c3d/////c3d////c3d////c3d////c3d//////s4B/////7OAf////+zgH////s4B////'
    '//7ZPz/////9sn5/////+2T8/////bJ+AACGAECSnABAAAACAABCQMGdDsGjkoEF3ACGAECS'
    'nABAAAACAABCQKOSgQfQAIYAQJKcAEAAAAIAAEJAo7OBCcSAgkmDQgAA8AD2ADgkHBgAAAAg'
    'AAAim////a/wf///2v8H///9r/B////a/wAAAACjpYELuACEAIBJToAgAAABAAAAQkCGAECS'
    'nABAAAACAABCQMEPDsGjkoENrACGAECSnABAAAACAABCQKOSgQ+gAIYAQJKcAEAAAAIAAEJA'
    'o7OBEZSAgkmDQgAA8AD2ADgkHBgAAAAgAAAim////a/wf///2v8H///9r/B////a/wAAAACj'
    'koETiACGAECSnABAAAACAABCQB9DtnWs54Iq+KOSgQAAAIYAQJKcAEAAAAIAAEJAo5KBAfQA'
    'hgBAkpwAQAAAAgAAQkAcU7tr7ruPs4EAt4r3gQHxggG68IEDu5CzggfQt4r3gQHxggG68IF0'
    'u5Gzgg+gt4v3gQHxggG68IIBh7uQs4IXcLeK94EB8YIDwvCBGLuRs4IfQLeL94EB8YIDwvCC'
    'ATa7kbOCJxC3i/eBAfGCA8LwggG6';

void main() {
  final bytes = base64Decode(_clip);

  for (final point in [0.0, 10.0]) {
    test('a local picture between two dark scenes at $point', () async {
      var unusable = false;
      final frame = await decodeVideoStill(
        base64Decode(_middle),
        'video/webm',
        point,
        onUnusableSample: () => unusable = true,
      );
      expect(unusable, isFalse);
      expect(frame!.rgba[0], greaterThan(200));
      expect(frame.rgba[1], lessThan(30));
      expect(frame.rgba[2], lessThan(30));
    });
  }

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

  test('a black tail can use an earlier buffered frame', () async {
    var unusable = false;
    final frame = await decodeVideoStill(
      bytes,
      'video/webm',
      5.5,
      onUnusableSample: () => unusable = true,
    );
    expect(unusable, isFalse);
    expect(frame!.rgba[0], greaterThan(200));
    expect(frame.rgba[1], lessThan(30));
    expect(frame.rgba[2], lessThan(30));
  });

  test('an entirely black sample leaves the artwork empty', () async {
    var unusable = false;
    final frame = await decodeVideoStill(
      base64Decode(_black),
      'video/webm',
      0,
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
