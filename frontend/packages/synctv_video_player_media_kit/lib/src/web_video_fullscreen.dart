import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter/foundation.dart';
import 'package:web/web.dart' as web;

// iPadOS can use a Macintosh user agent when requesting desktop sites.
bool get isMobileAppleWebKit {
  final navigator = web.window.navigator;
  final ua = navigator.userAgent;
  return ua.contains('AppleWebKit') &&
      (RegExp(r'iPad|iPhone|iPod').hasMatch(ua) ||
          ua.contains('Macintosh') && navigator.maxTouchPoints > 1);
}

/// Presents the already mounted video. All listeners belong to one request
/// and are detached before restoring the inline player.
class WebVideoFullscreen {
  WebVideoFullscreen(this.video);

  final web.HTMLVideoElement video;
  static const _events = [
    'webkitbeginfullscreen',
    'webkitendfullscreen',
    'webkitpresentationmodechanged',
    'play',
    'pause',
    'seeking',
    'seeked',
  ];
  late final _listener = _handleEvent.toJS;
  Timer? _deadline;
  Timer? _pendingChange;
  bool? _inlineControls;
  bool _playing = false;
  double? _requestedSeek;
  void Function(bool)? _onPlayback;
  void Function(Duration)? _onSeek;
  VoidCallback? _onExit;

  bool get interactionPending =>
      _inlineControls != null &&
      (_deadline != null || video.seeking || _pendingChange?.isActive == true);

  String? _method(String name, String legacy) {
    for (final key in [name, legacy]) {
      if (video.getProperty<JSAny?>(key.toJS)?.isA<JSFunction>() == true) {
        return key;
      }
    }
    return null;
  }

  String? get _mode =>
      video.getProperty<JSString?>('webkitPresentationMode'.toJS)?.toDart;

  bool get _displaying =>
      _mode == 'fullscreen' ||
      (_mode == null &&
          video
                  .getProperty<JSBoolean?>('webkitDisplayingFullscreen'.toJS)
                  ?.toDart ==
              true);

  bool get supported =>
      isMobileAppleWebKit &&
      video.isConnected &&
      video.readyState > 0 &&
      video.videoWidth > 0 &&
      _mode != 'picture-in-picture' &&
      video.getProperty<JSBoolean?>('webkitSupportsFullscreen'.toJS)?.toDart !=
          false &&
      _method('webkitEnterFullscreen', 'webkitEnterFullScreen') != null;

  bool enter({
    VoidCallback? onUnavailable,
    void Function(bool)? onPlaybackChanged,
    void Function(Duration)? onSeek,
    VoidCallback? onExit,
  }) {
    if (_inlineControls != null) return true;
    if (!supported) return false;
    _inlineControls = video.controls;
    _playing = !video.paused;
    _requestedSeek = video.seeking ? video.currentTime : null;
    _onPlayback = onPlaybackChanged;
    _onSeek = onSeek;
    _onExit = onExit;
    for (final name in _events) {
      video.addEventListener(name, _listener);
    }
    // webkitEnterFullscreen returns void. Some embedded browsers silently
    // ignore it; confirm via events or presentation state before falling back.
    _deadline = Timer(const Duration(milliseconds: 1500), () {
      if (_displaying) {
        _confirm();
      } else {
        _detach();
        onUnavailable?.call();
      }
    });
    try {
      video.controls = true;
      final method = _method('webkitEnterFullscreen', 'webkitEnterFullScreen')!;
      video.callMethod<JSAny?>(method.toJS);
      return true;
    } catch (_) {
      _detach();
      return false;
    }
  }

  void _confirm() {
    _deadline?.cancel();
    _deadline = null;
  }

  // Commands originating in the normal player must not be echoed back as
  // user actions when the media element emits asynchronous DOM events.
  void playbackCommand(bool playing) {
    if (_inlineControls == null) return;
    _pendingChange?.cancel();
    _playing = playing;
  }

  void seekCommand(double seconds) {
    if (_inlineControls != null) _requestedSeek = seconds;
  }

  void _handleEvent(web.Event event) {
    if (_inlineControls == null) return;
    switch (event.type) {
      case 'webkitbeginfullscreen':
        _confirm();
      case 'webkitendfullscreen':
        _finish();
      case 'webkitpresentationmodechanged':
        if (_displaying) {
          _confirm();
        } else if (_deadline == null) {
          _finish();
        }
      case 'seeking':
        _pendingChange?.cancel();
      case 'seeked':
        final requested = _requestedSeek;
        _requestedSeek = null;
        final t = video.currentTime;
        if (_deadline != null ||
            video.seeking ||
            !t.isFinite ||
            t < 0 ||
            (requested != null && (requested - t).abs() < 1)) {
          return;
        }
        _onSeek?.call(Duration(milliseconds: (t * 1000).round()));
      case 'play':
      case 'pause':
        _pendingChange?.cancel();
        final playing = event.type == 'play';
        if (_deadline != null || video.seeking || _playing == playing) return;
        // WebKit transiently pauses while scrubbing or dismissing its player.
        _pendingChange = Timer(Duration(milliseconds: playing ? 100 : 400), () {
          if (video.seeking || video.ended || video.paused == playing) return;
          _playing = playing;
          _onPlayback?.call(playing);
        });
    }
  }

  void _finish() {
    final onExit = _onExit;
    _detach();
    onExit?.call();
  }

  void _detach() {
    _confirm();
    _pendingChange?.cancel();
    _pendingChange = null;
    for (final name in _events) {
      video.removeEventListener(name, _listener);
    }
    video.controls = _inlineControls ?? video.controls;
    _inlineControls = null;
    _onPlayback = null;
    _onSeek = null;
    _onExit = null;
  }

  void reset() {
    if (_inlineControls == null) return;
    final active = _deadline == null || _displaying;
    _detach();
    if (!active) return;
    try {
      final method = _method('webkitExitFullscreen', 'webkitExitFullScreen');
      if (method != null) video.callMethod<JSAny?>(method.toJS);
    } catch (_) {
      // The system may already be dismissing the video.
    }
  }
}
