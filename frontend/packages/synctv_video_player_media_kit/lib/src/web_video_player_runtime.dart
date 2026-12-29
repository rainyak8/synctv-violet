import 'dart:async';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';
import 'dart:ui_web' as ui_web;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:media_kit/media_kit.dart';
import 'package:video_player_platform_interface/video_player_platform_interface.dart';
import 'package:web/web.dart' as web;

import 'video_player_runtime.dart';
import 'web_engine_loader.dart';
import 'web_playback_engine.dart';
import 'web_video_fullscreen.dart';
import 'web_video_playback_controller.dart';

const bool usesPlatformWebVideoPlayerRuntime = true;

enum _Thaw { frozen, resumed, hiddenPlay, waitingForIdle }

// Only the bitrate-limited variants can afford a longer rewind window.
// At the HD peak of 2.2 Mbps, 210 seconds holds at most ~58 MB of media.
@visibleForTesting
int renditionRewindSeconds(double? memoryGiB) => switch (memoryGiB ?? 4) {
  >= 8 => 210,
  <= 2 => 24,
  _ => 60,
};

bool get browserPictureInPictureAvailable =>
    web.document.has('pictureInPictureEnabled') &&
    web.document.pictureInPictureEnabled &&
    web.HTMLVideoElement().has('requestPictureInPicture');

VideoPlayerRuntime createPlatformWebVideoPlayerRuntime(int textureId) =>
    WebVideoPlayerRuntime(textureId);

@visibleForTesting
void restoreMountedWebVideoStyle(web.HTMLVideoElement video) {
  video.style
    ..position = ''
    ..left = ''
    ..top = ''
    ..width = '100%'
    ..height = '100%';
}

class WebVideoPlayerRuntime
    implements
        VideoPlayerRuntime,
        BrowserOriginalRuntime,
        OpeningIndexRuntime,
        NativeOpeningRuntime,
        AdaptiveAudioTrackRuntime,
        EmbeddedSubtitleRuntime,
        AdaptiveVideoTrackRuntime,
        VideoSharpeningRuntime,
        WebVideoPlayerOptionsRuntime,
        NativeVideoFullscreenRuntime,
        PictureInPictureRuntime {
  WebVideoPlayerRuntime(int textureId)
    : _viewType = 'synctv-video-player-$textureId',
      _video = web.HTMLVideoElement()
        ..id = 'synctv-video-element-$textureId'
        ..style.border = 'none'
        ..style.height = '100%'
        ..style.width = '100%'
        ..style.objectFit = 'contain'
        ..autoplay = false
        ..controls = false
        ..playsInline = true {
    ui_web.platformViewRegistry.registerViewFactory(_viewType, (viewId) {
      _playback.prepareForMount();
      restoreMountedWebVideoStyle(_video);
      return _video;
    });
    // Adaptive engines can begin fetching a manifest before Flutter mounts the
    // platform view. Keep the element in the document until HtmlElementView
    // adopts it, then clear the temporary off-screen placement above.
    _video.style
      ..position = 'fixed'
      ..left = '-10000px'
      ..top = '-10000px'
      ..width = '1px'
      ..height = '1px';
    web.document.body?.append(_video);
    _subscribeToMediaEvents();
  }

  static final _engineLoader = WebEngineLoader();
  static const _hlsBundle = WebEngineBundle(
    path: 'playback/hls-1.7.4.min.js',
    integrity: 'sha256-z8cMyen8Y9BxkZ4IdnCrx2DI/RvIibiFiAJuTSIZO74=',
    globalName: 'Hls',
  );
  static final _renditionPath = RegExp(
    r'^/api/violet-mkv/v1/(adaptive|smooth|hd)\.m3u8/api/playback-providers/',
  );
  static final _textMaster = RegExp(
    r'^/api/violet-mkv/v1/text-(?:adaptive|smooth|hd)\.m3u8/'
    r'api/playback-providers/[\w~-]+/alist/[\w~-]+/files/violet_mkv/0$',
  );
  static final _appleMaster = RegExp(
    r'^/api/violet-mkv/v1/((?:hevc-)?(?:master|external)|(?:text-)?(?:hd|smooth|adaptive))\.m3u8/'
    r'api/playback-providers/[\w~-]+/alist/[\w~-]+/files/violet_mkv/0'
    r'\?sig=(?:[\w.~-]|%[\da-fA-F]{2})+&uid=(?:[\w.~-]|%[\da-fA-F]{2})+&exp=\d{1,16}$',
  );
  static final _textTrack = RegExp(
    r'^/api/violet-mkv/v1/(?:hevc-|text-)?cc-(\d{1,8})\.m3u8/api/playback-providers/',
  );
  static const _dashBundle = WebEngineBundle(
    path: 'playback/dash-5.3.0.min.js',
    integrity: 'sha256-39n1yw49U3LT5e7HCb3aZE8hw4GvSgG+L3piQ50B49s=',
    globalName: 'dashjs',
  );
  static const _mpegTsBundle = WebEngineBundle(
    path: 'playback/mpegts-1.8.2.js',
    integrity: 'sha256-vaMXSHNqacthDC7fRiPmM/H09Htb2oNmjI0oflGww6g=',
    globalName: 'mpegts',
  );

  final String _viewType;
  final web.HTMLVideoElement _video;
  late final _fullscreen = WebVideoFullscreen(_video);
  late final _playback = WebVideoPlaybackController(
    _video,
    onError: reportOpenError,
  );
  final StreamController<VideoEvent> _events = StreamController<VideoEvent>();
  final StreamController<AdaptiveVideoTrackSnapshot> _adaptiveTracks =
      StreamController<AdaptiveVideoTrackSnapshot>.broadcast();
  final StreamController<AdaptiveAudioTrackSnapshot> _adaptiveAudioTracks =
      StreamController<AdaptiveAudioTrackSnapshot>.broadcast();
  final StreamController<bool> _pictureInPictureEvents =
      StreamController<bool>.broadcast();
  final List<StreamSubscription<Object?>> _subscriptions = [];
  final List<JSFunction> _engineCallbacks = [];

  JSObject? _engine;
  web.AbortController? _readerAbort;
  JSObject? _reader;
  String? _nativeRetry;
  String? _readerFailure;
  WebPlaybackEngine? _engineKind;
  @override
  final ValueNotifier<VideoOutput?> videoOutput = ValueNotifier(null);
  VideoDelivery? _delivery;
  bool _mkvHls = false;
  bool _canTryBrowserOriginal = false;
  bool? _remoteBeforeLocal;
  bool _useManagedSource = false;

  @override
  bool get canTryBrowserOriginal => !_disposed && _canTryBrowserOriginal;

  // Safari's system HLS playback needs HEVC in fMP4. Hls.js can remux the
  // gateway transport stream locally, but only if the decoder accepts Main10.
  bool _supportsLocalOriginal(String api) {
    try {
      // ManagedMediaSource may need remote playback disabled while attached.
      // Leave the system player in charge on WebViews without the property.
      if (_video.getProperty<JSBoolean?>('disableRemotePlayback'.toJS) ==
          null) {
        return false;
      }
      final source = globalContext.getProperty<JSObject?>(api.toJS);
      if (source == null) return false;
      bool supports(String video) => source
          .callMethod<JSBoolean>(
            'isTypeSupported'.toJS,
            'video/mp4; codecs="$video, mp4a.40.2"'.toJS,
          )
          .toDart;
      return supports('avc1.42E01E') && supports('hvc1.2.4.L153.B0');
    } catch (_) {
      return false;
    }
  }

  void _restoreRemotePlayback() {
    final previous = _remoteBeforeLocal;
    _remoteBeforeLocal = null;
    if (previous != null) _video.disableRemotePlayback = previous;
  }

  void Function()? _retryWithoutHevc;
  ({String? id})? _subtitleChoice;
  void Function()? _onAdaptiveSeek;
  bool _sharpeningEnabled = true;
  web.SVGSVGElement? _sharpeningSvg;
  bool _initialized = false;
  bool _buffering = false;
  final _bufferSampleAge = Stopwatch();
  List<DurationRange> _lastBuffered = const [];
  bool _disposed = false;
  int _mediaGeneration = 0;
  Timer? _initializationTimeoutTimer;
  Timer? _directMonitor;
  _Thaw? _thaw;
  Timer? _thawCheck;
  int _directProgress = 0;
  int _nativeProgress = 0;
  web.EventHandler? _onContextMenu;
  web.EventHandler? _onEnterPictureInPicture;
  web.EventHandler? _onLeavePictureInPicture;
  List<AdaptiveVideoTrackInfo> _tracks = const [];
  List<AdaptiveAudioTrackInfo> _audioTracks = const [];
  final Map<String, String> _dashRepresentationIds = {};
  final Map<String, JSObject> _dashVideoTrackObjects = {};
  final Map<String, JSObject> _dashAudioTrackObjects = {};
  String _selectedTrackId = 'auto';
  String _selectedAudioTrackId = 'auto';
  bool _dashAutomaticSelection = true;
  String? _dashAutomaticVideoAdaptationId;
  String? _pendingDashVideoTrackId;

  @override
  Stream<VideoEvent> get events => _events.stream;

  @override
  Stream<AdaptiveVideoTrackSnapshot> get adaptiveVideoTracks async* {
    yield _adaptiveTrackSnapshot;
    yield* _adaptiveTracks.stream;
  }

  @override
  Stream<AdaptiveAudioTrackSnapshot> get adaptiveAudioTracks async* {
    yield _adaptiveAudioTrackSnapshot;
    yield* _adaptiveAudioTracks.stream;
  }

  @override
  Stream<bool> get pictureInPictureEvents async* {
    yield _isPictureInPictureActive;
    yield* _pictureInPictureEvents.stream;
  }

  bool get _isPictureInPictureActive =>
      browserPictureInPictureAvailable &&
      web.document.pictureInPictureElement == _video;

  @visibleForTesting
  bool get hasActiveEngineForTesting => _engine != null;

  @override
  bool get sharpeningAvailable => _mkvHls && !_disposed;

  @override
  bool get sharpeningEnabled => _sharpeningEnabled;

  @override
  set sharpeningEnabled(bool enabled) {
    if (!sharpeningAvailable) return;
    _sharpeningEnabled = enabled;
    _updateSharpening();
  }

  void _updateSharpening() {
    if (!sharpeningAvailable || !_sharpeningEnabled) {
      if (_sharpeningSvg != null) {
        _video.style.removeProperty('filter');
        _sharpeningSvg?.remove();
        _sharpeningSvg = null;
      }
      return;
    }
    if (_sharpeningSvg != null) return;
    final body = web.document.body;
    if (body == null) return;
    final id = '$_viewType-sharpen';
    final kernel = web.SVGFEConvolveMatrixElement()
      ..setAttribute('order', '3')
      ..setAttribute('kernelMatrix', '0 -0.1 0 -0.1 1.4 -0.1 0 -0.1 0')
      ..setAttribute('divisor', '1')
      ..setAttribute('edgeMode', 'duplicate')
      ..setAttribute('preserveAlpha', 'true');
    final filter = web.SVGFilterElement()
      ..id = id
      ..setAttribute('x', '0%')
      ..setAttribute('y', '0%')
      ..setAttribute('width', '100%')
      ..setAttribute('height', '100%')
      ..setAttribute('color-interpolation-filters', 'sRGB')
      ..appendChild(kernel);
    final svg = web.SVGSVGElement()
      ..setAttribute('width', '0')
      ..setAttribute('height', '0')
      ..setAttribute('aria-hidden', 'true')
      ..style.position = 'absolute'
      ..appendChild(filter);
    body.appendChild(svg);
    _sharpeningSvg = svg;
    _video.style.filter = 'url(#$id)';
  }

  @override
  Duration get position => Duration(
    milliseconds: (_video.currentTime * Duration.millisecondsPerSecond).round(),
  );

  @override
  Future<void> open(Media media) async {
    if (_disposed) throw StateError('Video player has been disposed');
    if (media.httpHeaders?.isNotEmpty ?? false) {
      throw PlatformException(
        code: 'web_media_headers_unsupported',
        message: 'The browser cannot attach custom headers to media requests. Use a provider proxy route.',
      );
    }

    final generation = ++_mediaGeneration;
    await _resetMedia();
    if (!_isCurrentMediaGeneration(generation)) return;
    final resolvedUri = _resolveMediaUri(media.uri);
    final uri = Uri.parse(resolvedUri);
    final hint = media.extras?['formatHint'] as String?;
    final isLive = media.extras?['isLive'] == 'true';
    final start = media.extras?['startSeconds'];
    // Media fragments are local to the element, outside the signed query.
    final fragment =
        !isLive &&
            !uri.hasFragment &&
            start is num &&
            start.isFinite &&
            start >= 0.001
        ? '#t=${start.toStringAsFixed(3)}'
        : '';
    Future<void> openFile(String format) async {
      final local = !isLive && !uri.hasFragment && !isMobileAppleWebKit
          ? await _openReader(resolvedUri, format, generation)
          : null;
      if (!_isCurrentMediaGeneration(generation)) return;
      final failure = _readerFailure;
      if (failure != null) {
        // An explicitly rejected request must not fall through to the same
        // media URL in a native video element.
        _releaseReader();
        reportOpenError(PlatformException(code: failure), StackTrace.current);
        return;
      }
      if (local != null) _nativeRetry = '$resolvedUri$fragment';
      _openNative('${local ?? resolvedUri}$fragment');
    }

    if (hint != null && hint.startsWith('violet-direct-')) {
      _engineKind = WebPlaybackEngine.progressive;
      _delivery = VideoDelivery.file;
      _monitorDirectFile(generation, mkv: hint == 'violet-direct-mkv');
      await openFile(hint.substring('violet-direct-'.length));
      return;
    }
    final transport = detectWebPlaybackTransport(formatHint: hint, uri: uri);
    // Apple's system video player needs the native HLS pipeline. Chrome
    // may claim native HLS but hide VTT tracks, so keep MSE elsewhere.
    final nativeHls =
        _video.canPlayType('application/vnd.apple.mpegurl').isNotEmpty ||
        (isMobileAppleWebKit &&
            _video.canPlayType('application/x-mpegURL').isNotEmpty);
    final appleVariant =
        !isLive &&
            nativeHls &&
            isMobileAppleWebKit &&
            transport == WebPlaybackTransport.hls &&
            uri.userInfo.isEmpty &&
            (uri.scheme == 'https' || uri.scheme == 'http') &&
            uri.origin == web.window.location.origin
        ? _appleMaster.firstMatch('${uri.path}?${uri.query}')?.group(1)
        : null;
    if (appleVariant != null) {
      final mse = _supportsLocalOriginal('MediaSource');
      _useManagedSource = !mse && _supportsLocalOriginal('ManagedMediaSource');
      _canTryBrowserOriginal = mse || _useManagedSource;
    }
    // Only an explicit local selection should displace the system player.
    final preferLocal = appleVariant?.startsWith('hevc-') == true;
    final nativeSource = preferLocal
        ? resolvedUri.replaceFirst(
            '/api/violet-mkv/v1/hevc-',
            '/api/violet-mkv/v1/',
          )
        : resolvedUri;
    _mkvHls =
        preferLocal && _canTryBrowserOriginal ||
        transport == WebPlaybackTransport.hls &&
            uri.path.contains('/api/violet-mkv/v1/') &&
            !(isMobileAppleWebKit && nativeHls) &&
            globalContext.has('MediaSource') &&
            web.MediaSource.isTypeSupported(
              'video/mp4; codecs="avc1.42E01E, mp4a.40.2"',
            );
    _updateSharpening();
    final engine = selectWebPlaybackEngine(
      transport: transport,
      nativeHls: !_mkvHls && nativeHls,
    );
    _engineKind = engine;

    switch (engine) {
      case WebPlaybackEngine.progressive:
        _delivery = VideoDelivery.file;
        await openFile(hint?.trim().toLowerCase() ?? '');
      case WebPlaybackEngine.nativeHls:
        _delivery = VideoDelivery.nativeHls;
        _openNative(
          uri.path.contains('/api/violet-mkv/v1/')
              ? '${_plainRendition(nativeSource) ?? nativeSource}$fragment'
              : resolvedUri,
        );
      case WebPlaybackEngine.hlsJs:
        final hint = _mkvHls && !isLive && start is double ? start : null;
        if (preferLocal && _canTryBrowserOriginal) {
          _remoteBeforeLocal = _video.disableRemotePlayback;
        }
        if (await _openHls(nativeSource, generation, hint)) {
          _scheduleInitializationTimeout();
        }
      case WebPlaybackEngine.dashJs:
        if (await _openDash(resolvedUri, generation)) {
          _scheduleInitializationTimeout();
        }
      case WebPlaybackEngine.mpegTsJs:
        if (await _openMpegTs(resolvedUri, transport, generation, isLive)) {
          _scheduleInitializationTimeout();
        }
    }
  }

  bool _isCurrentMediaGeneration(int generation) =>
      !_disposed && generation == _mediaGeneration;

  // The optional reader is a transport for signed files only. An old
  // service worker, unavailable CORS or a slow probe leaves native playback
  // intact. No provider headers are attached to the probe.
  Future<String?> _openReader(
    String source,
    String format,
    int generation,
  ) async {
    final api = globalContext.getProperty<JSObject?>('VioletReader'.toJS);
    if (api == null) return null;
    final abort = web.AbortController();
    _readerAbort = abort;
    final isProxy = source.startsWith(
      '${web.window.location.origin}/api/playback-providers/',
    );
    final options = JSObject()
      ..setProperty(
        'onFailure'.toJS,
        ((JSString reason) {
          if (!_isCurrentMediaGeneration(generation) || abort.signal.aborted) {
            return;
          }
          _clearThaw();
          final code = switch (reason.toDart) {
            'denied' || 'expired' => 'media_access_denied',
            'busy' => 'media_reader_busy',
            'invalid-range' when isProxy => 'media_reader_invalid_range',
            _ => null,
          };
          if (code == null || _readerFailure != null) return;
          final session = _reader;
          if (session != null) {
            final local = session.getProperty<JSString>('url'.toJS).toDart;
            if (_video.src.split('#').first != local) return;
          }
          _readerFailure = code;
          _nativeRetry = null;
          if (session == null) return;
          // Chrome can keep showing an already decoded frame after the
          // stream failed. Clear only this generation's exact session.
          _releaseReader();
          _playback.pause();
          _setBuffering(false);
          _video.removeAttribute('src');
          _video.load();
          reportOpenError(PlatformException(code: code), StackTrace.current);
        }).toJS,
      );
    final isProxyIndex =
        _directMonitor == null &&
        (format == 'mp4' || format == 'm4v') &&
        isProxy;
    try {
      final session = await api
          .callMethodVarArgs<JSPromise<JSObject?>>('open'.toJS, [
            source.toJS,
            format.toJS,
            _video,
            abort.signal,
            options,
          ])
          .toDart
          .timeout(
            isProxyIndex
                ? const Duration(milliseconds: 3700)
                : const Duration(seconds: 2),
          );
      if (session == null || !_isCurrentMediaGeneration(generation)) {
        abort.abort();
        return null;
      }
      final local = session.getProperty<JSString>('url'.toJS).toDart;
      if (!local.startsWith(
        '${web.window.location.origin}/__violet_stream__/',
      )) {
        abort.abort();
        return null;
      }
      _reader = session;
      return local;
    } catch (_) {
      abort.abort();
      return null;
    }
  }

  @override
  int get openingIndexBytes {
    final session = _reader;
    if (session == null ||
        _disposed ||
        _initialized ||
        _readerFailure != null) {
      return 0;
    }
    try {
      final local = session.getProperty<JSString>('url'.toJS).toDart;
      if (_video.src.split('#').first != local) return 0;
      final stats = session.callMethod<JSObject>('stats'.toJS);
      if (stats.getProperty<JSString>('mode'.toJS).toDart != 'ranges') {
        return 0;
      }
      final size = stats.getProperty<JSNumber?>('indexBytes'.toJS)?.toDartInt;
      if (size == null || size <= 0 || size > 4 * 1024 * 1024) return 0;
      final delivered = stats.getProperty<JSNumber>('delivered'.toJS).toDartInt;
      return delivered.clamp(0, size);
    } catch (_) {
      // Old workers and already released sessions keep the normal deadline.
      return 0;
    }
  }

  @override
  int get nativeOpeningProgress {
    if (_disposed ||
        _initialized ||
        _reader != null ||
        _readerFailure != null ||
        _directMonitor != null ||
        _engineKind != WebPlaybackEngine.progressive ||
        _video.error != null ||
        _video.readyState != 0 ||
        _video.currentSrc.isEmpty ||
        _video.currentSrc.split('#').first != _video.src.split('#').first) {
      return 0;
    }
    return _nativeProgress;
  }

  void _releaseReader({bool failed = false}) {
    _clearThaw();
    final session = _reader;
    _reader = null;
    _nativeRetry = null;
    try {
      session?.callMethod<JSAny?>((failed ? 'failed' : 'dispose').toJS);
    } catch (_) {
      // A worker update must not interrupt controller teardown.
    }
    _readerAbort?.abort();
    _readerAbort = null;
  }

  void _openNative(String uri) {
    _video.src = uri;
    _video.load();
  }

  // Browsers can silently skip an unsupported MKV audio track while continuing
  // to play video. Inspect the actual element, without requiring CORS access
  // to the media or interpreting autoplay muting as a missing track.
  void _monitorDirectFile(int generation, {required bool mkv}) {
    final before = _readInt(_video, 'webkitAudioDecodedByteCount') ?? 0;
    var last = 0.0;
    var stalled = 0;
    var playing = 0;
    var progress = 0;
    var idle = 0;
    _directMonitor = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!_isCurrentMediaGeneration(generation)) {
        timer.cancel();
        return;
      }
      final now = _video.currentTime;
      final advancing = now > last && !_video.seeking && _video.readyState >= 2;
      final scrubbing = _video.seeking && now != last;
      last = now;
      idle = progress == _directProgress ? idle + 1 : 0;
      progress = _directProgress;
      if (!_initialized) {
        // Allow the normal seven-second startup budget while metadata is
        // arriving. Fail sooner for a silent connection with no media data.
        if (_video.readyState == 0 && idle >= 4) {
          reportOpenError(
            PlatformException(code: 'direct_no_data'),
            StackTrace.current,
          );
        }
        return;
      }
      if (_video.paused || _video.ended || scrubbing) {
        stalled = 0;
        idle = 0;
        return;
      }
      if (advancing) {
        stalled = 0;
        idle = 0;
        // Only MKV has the audio conversion fallback. A silent MP4 or WebM
        // is valid, and fetching it through the proxy cannot add a track.
        if (!mkv || ++playing != 2) return;
        final bytes = _readInt(_video, 'webkitAudioDecodedByteCount');
        final tracks = _readInt(
          _video.getProperty<JSAny?>('audioTracks'.toJS),
          'length',
        );
        final audio = bytes != null
            ? bytes > before
            : _readBool(_video, 'mozHasAudio') ??
                  (tracks != null ? tracks > 0 : null);
        if (audio == true) return;
      } else {
        final noData = !_video.seeking && _video.readyState < 2 && idle >= 6;
        // A range seek can keep currentTime fixed until a keyframe arrives.
        // Give active downloads more time, but cap even continuous progress
        // so a broken decoder cannot leave the player spinning forever.
        final limit = _video.seeking && idle < 6 ? 24 : 12;
        if (++stalled < limit && !noData) return;
      }
      reportOpenError(
        PlatformException(
          code: advancing ? 'direct_audio_unavailable' : 'direct_stalled',
        ),
        StackTrace.current,
      );
    });
  }

  // Keep the signed provider URL byte-for-byte intact, including escaping.
  // Explicit quality choices and third-party manifests never opt in.
  String? _hevcMaster(String source) {
    if (!_mkvHls) return null;
    const path = '/api/violet-mkv/v1/';
    final prefix = source.startsWith(path)
        ? path
        : web.window.location.origin + path;
    if (!source.startsWith(prefix)) return null;
    if (!const ['master', 'external'].any(
      (name) => source.startsWith(
        '$name.m3u8/api/playback-providers/',
        prefix.length,
      ),
    )) {
      return null;
    }
    if (_remoteBeforeLocal == null &&
        !web.MediaSource.isTypeSupported(
          'video/mp4; codecs="hvc1.2.4.L153.B0, mp4a.40.2"',
        )) {
      return null;
    }
    return source.replaceRange(prefix.length, prefix.length, 'hevc-');
  }

  // Native players cannot intercept a legacy gateway's 404. Keep their
  // original rendition URL and try the optional caption master on MSE.
  String? _plainRendition(String source) {
    final uri = Uri.base.resolve(source);
    if (!_textMaster.hasMatch(uri.path) ||
        uri.origin != web.window.location.origin) {
      return null;
    }
    return source.replaceFirst(
      '/api/violet-mkv/v1/text-',
      '/api/violet-mkv/v1/',
    );
  }

  Future<bool> _openHls(
    String uri,
    int generation,
    double? startSeconds,
  ) async {
    final constructor = await _engineLoader.load(_hlsBundle) as JSFunction;
    if (!_isCurrentMediaGeneration(generation)) return false;
    final supported = constructor.callMethod<JSBoolean>('isSupported'.toJS);
    if (!supported.toDart) {
      throw PlatformException(
        code: 'hls_mse_unsupported',
        message: 'HLS.js cannot initialize in this browser.',
      );
    }
    final plain = _plainRendition(uri);
    _attachHls(
      constructor,
      plain ?? uri,
      generation,
      startSeconds,
      hevc: _hevcMaster(uri),
      text: plain == null ? null : uri,
    );
    return true;
  }

  void _attachHls(
    JSFunction constructor,
    String uri,
    int generation,
    double? startSeconds, {
    String? hevc,
    String? text,
  }) {
    final source = Uri.base.resolve(uri);
    final gateway = _mkvHls && source.origin == web.window.location.origin;
    final rendition = gateway
        ? _renditionPath.firstMatch(source.path)?.group(1)
        : null;
    _delivery = rendition == null ? VideoDelivery.hls : VideoDelivery.avcEncode;
    final rewindSeconds = rendition == null
        ? 24
        : renditionRewindSeconds(
            web.window.navigator
                .getProperty<JSNumber?>('deviceMemory'.toJS)
                ?.toDartDouble,
          );
    const errorRetries = 2;
    var denied = false;

    // hls.js normally treats a status of zero as retryable only when
    // navigator.onLine is false. A connection reset can leave it true.
    // Use the existing one- and two-second backoffs when playback can
    // cover the wait plus a second to resume the same fragment.
    JSBoolean retryFragment(
      JSAny? _,
      JSNumber count,
      JSBoolean timeout,
      JSAny? response,
      JSBoolean normal,
    ) {
      final attempt = count.toDartInt;
      if (denied ||
          !_isCurrentMediaGeneration(generation) ||
          attempt < 0 ||
          attempt >= errorRetries) {
        return false.toJS;
      }
      if (normal.toDart || timeout.toDart || _readInt(response, 'code') != 0) {
        return normal;
      }
      if (!_initialized || _video.seeking || _video.readyState < 2) {
        return false.toJS;
      }
      final position = _video.currentTime;
      final speed = _video.playbackRate;
      final needed = (attempt == 0 ? 2 : 3) * (speed > 1 ? speed : 1);
      final ranges = _video.buffered;
      for (var i = 0; i < ranges.length; i++) {
        if (ranges.start(i) <= position && ranges.end(i) - position >= needed) {
          return true.toJS;
        }
      }
      return false.toJS;
    }

    final config = <String, Object?>{
      'enableWorker': true,
      // A single 4K GOP can take several seconds to transfer. Feed MSE
      // while it arrives, only on the same-origin Main10 opt-in route.
      if (hevc != null && globalContext.has('ReadableStream'))
        'progressive': true,
      'lowLatencyMode': !_mkvHls,
      if (_remoteBeforeLocal != null)
        'preferManagedMediaSource': _useManagedSource,
      'backBufferLength': _mkvHls ? rewindSeconds : 60,
      if (_mkvHls) ...{
        'startPosition': ?startSeconds,
        // A cold seek may start in the last few frames of the first segment.
        if (rendition == 'adaptive') 'startLevel': 0,
        'maxBufferLength': 60,
        'maxMaxBufferLength': 90,
        // hls.js uses this byte target to extend the 60s buffer up to 90s.
        'maxBufferSize': 48 * 1024 * 1024,
        // A cold range read and audio conversion happen before the first
        // response byte. Avoid restarting that work after just ten seconds.
        for (final policy in [
          'manifestLoadPolicy',
          'playlistLoadPolicy',
          'fragLoadPolicy',
        ])
          policy: {
            'default': {
              // The master may need a cold head read and a trailing MKV
              // index. Let the server finish it before starting a duplicate.
              'maxTimeToFirstByteMs': policy == 'playlistLoadPolicy'
                  ? 60000
                  : 145000,
              'maxLoadTimeMs': policy == 'playlistLoadPolicy' ? 75000 : 180000,
              'timeoutRetry': {
                'maxNumRetry': 1,
                'retryDelayMs': 500,
                'maxRetryDelayMs': 1000,
              },
              'errorRetry': {
                'maxNumRetry': errorRetries,
                'retryDelayMs': 1000,
                'maxRetryDelayMs': 4000,
                if (rendition != null && policy == 'fragLoadPolicy')
                  'shouldRetry': retryFragment.toJS,
              },
            },
          },
      },
    }.jsify();
    final hls = constructor.callAsConstructor<JSObject>(config);
    _engine = hls;
    void detach() {
      // Invalidate callbacks before destroy can dispatch more errors.
      _engine = null;
      _engineCallbacks.clear();
      _onAdaptiveSeek = null;
      _delivery = null;
      videoOutput.value = null;
      _playback.pause();
      hls.callMethod<JSAny?>('destroy'.toJS);
      _video.removeAttribute('src');
      _video.load();
    }

    void reopen() {
      _retryWithoutHevc = null;
      final position = _video.currentTime;
      final playing = !_video.paused;
      detach();
      final resume = position.isFinite && (_initialized || position > 0)
          ? position
          : startSeconds;
      if (_remoteBeforeLocal != null) {
        _restoreRemotePlayback();
        _mkvHls = false;
        _engineKind = WebPlaybackEngine.nativeHls;
        _delivery = VideoDelivery.nativeHls;
        _updateSharpening();
        final original = uri.split('#').first;
        _openNative(
          resume != null && resume > 0
              ? '$original#t=${resume.toStringAsFixed(3)}'
              : original,
        );
      } else {
        _attachHls(constructor, uri, generation, resume);
      }
      if (playing) unawaited(play().catchError(reportOpenError));
    }

    if (hevc != null) _retryWithoutHevc = reopen;

    final events = constructor.getProperty<JSObject>('Events'.toJS);
    final fatalErrorPolicy = WebHlsFatalErrorPolicy();
    _bindEngineEvent(hls, events.getProperty<JSAny>('ERROR'.toJS), (_, data) {
      if (denied) return;
      final statusCode = _readInt(
        _asObject(data)?.getProperty<JSAny?>('response'.toJS),
        'code',
      );
      // The compatibility master and every rendition share the same grant.
      // A rejection also invalidates any already buffered frames.
      if (gateway &&
          (statusCode == 401 || statusCode == 403 || statusCode == 410)) {
        denied = true;
        _retryWithoutHevc = null;
        hls.callMethod<JSAny?>('stopLoad'.toJS);
        detach();
        _reportHlsFatal(data, statusCode: statusCode);
        return;
      }
      final retry = _retryWithoutHevc;
      final details = _readString(data, 'details');
      final type = _readString(data, 'type');
      final fatal = _readBool(data, 'fatal') == true;
      if (text != null && statusCode == 404 && details == 'manifestLoadError') {
        reopen();
        return;
      }
      // A network outage says nothing about decoder support. Keep retries
      // on the same source except for an old gateway or unsupported GOP.
      if (retry != null &&
          ((statusCode == 404 && details == 'manifestLoadError') ||
              statusCode == 422 ||
              (fatal &&
                  (type == 'mediaError' ||
                      details == 'manifestIncompatibleCodecsError')))) {
        retry();
        return;
      }
      // hls.js emits ERROR as fatal only after its internal retries are
      // exhausted, so a fatal error still admits in-place recovery; rebuilding
      // the player (which also restarts the media from scratch) is the last
      // resort. WebHlsFatalErrorPolicy implements the recovery recipe with
      // budgets, so a persistently broken stream still reports and tears
      // down. Only the manifest details need special handling: startLoad()
      // never re-triggers the manifest load (PlaylistLoader.startLoad is
      // empty and the level/stream controllers no-op without a parsed
      // manifest), so manifest failures recover via loadSource().
      if (!fatal) return;
      // A rendition already had hls.js's internal retries. Let the room
      // player restore the original once, without a second retry loop here.
      if (rendition != null) {
        _reportHlsFatal(data, statusCode: statusCode);
        return;
      }
      switch (fatalErrorPolicy.handle(type: type, statusCode: statusCode)) {
        case WebHlsFatalErrorAction.startLoad:
          if (details == 'manifestLoadError' ||
              details == 'manifestLoadTimeOut') {
            hls.callMethod<JSAny?>(
              'loadSource'.toJS,
              (hevc ?? text ?? uri).toJS,
            );
          } else {
            hls.callMethod<JSAny?>('startLoad'.toJS);
          }
        case WebHlsFatalErrorAction.recoverMediaError:
          hls.callMethod<JSAny?>('recoverMediaError'.toJS);
        case WebHlsFatalErrorAction.swapAudioCodecAndRecoverMediaError:
          hls.callMethod<JSAny?>('swapAudioCodec'.toJS);
          hls.callMethod<JSAny?>('recoverMediaError'.toJS);
        case WebHlsFatalErrorAction.report:
          _reportHlsFatal(data, statusCode: statusCode);
      }
    });
    // A single fast response (especially a cache hit) is a poor bandwidth
    // estimate. Let the player append a full follow-up segment before it
    // starts paying the higher decode and transfer cost of HD.
    final adaptive = rendition == 'adaptive';
    var bufferedSegments = 0;
    _bindEngineEvent(hls, events.getProperty<JSAny>('MANIFEST_PARSED'.toJS), (
      _,
      data,
    ) {
      // The gateway returns ordinary AVC playlists for non-HEVC files.
      // Only a real HEVC child warrants another attempt on decode failure.
      final hevcVideo =
          hevc != null &&
          _readObjectArray(hls, 'levels').any((level) {
            final child = _readString(level, 'uri');
            final path = child == null ? null : Uri.tryParse(child)?.path;
            return path != null &&
                path.startsWith(
                  '/api/violet-mkv/v1/hevc-video.m3u8/api/playback-providers/',
                );
          });
      if (!hevcVideo) _retryWithoutHevc = null;
      if (gateway && rendition == null) {
        final tags = _asObject(data)?.getProperty<JSAny?>('sessionData'.toJS);
        final tag = _asObject(tags)
            ?.getProperty<JSAny?>('wiki.violet.video'.toJS);
        // Older AVC masters do not say whether the video was re-encoded.
        _delivery = hevcVideo
            ? VideoDelivery.hevcCopy
            : switch (_readString(tag, 'VALUE')) {
                'avc-copy' => VideoDelivery.avcCopy,
                'avc-encode' => VideoDelivery.avcEncode,
                _ => VideoDelivery.hls,
              };
      }
      if (adaptive && bufferedSegments < 2) {
        hls.setProperty('autoLevelCapping'.toJS, 0.toJS);
      }
      _refreshHlsTracks();
    });
    if (adaptive) {
      _onAdaptiveSeek = () {
        if (_readBool(hls, 'autoLevelEnabled') != true) return;
        final position = _video.currentTime;
        final ranges = _video.buffered;
        for (var i = 0; i < ranges.length; i++) {
          if (ranges.start(i) <= position && position < ranges.end(i)) return;
        }
        // A distant seek discards the buffer in front of the playhead.
        // Capping alone leaves hls.js's previous HD choice queued.
        bufferedSegments = 0;
        hls.setProperty('autoLevelCapping'.toJS, 0.toJS);
        hls.setProperty('nextAutoLevel'.toJS, 0.toJS);
      };
      _bindEngineEvent(hls, events.getProperty<JSAny>('FRAG_BUFFERED'.toJS), (
        _,
        data,
      ) {
        if (bufferedSegments >= 2) return;
        final frag = _asObject(data)?.getProperty<JSAny?>('frag'.toJS);
        if (_readString(frag, 'type') != 'main') return;
        if (++bufferedSegments == 2) {
          hls.setProperty('autoLevelCapping'.toJS, (-1).toJS);
        }
      });
    }
    _bindEngineEvent(hls, events.getProperty<JSAny>('LEVEL_SWITCHED'.toJS), (
      _,
      data,
    ) {
      final level = _readInt(data, 'level');
      if (level != null) {
        _selectedTrackId = hlsSelectedTrackId(
          manualLevel: _readInt(hls, 'manualLevel'),
        );
        _emitAdaptiveTracks();
      }
    });
    hls.callMethod<JSAny?>('loadSource'.toJS, (hevc ?? text ?? uri).toJS);
    if (identical(hls, _engine)) {
      hls.callMethod<JSAny?>('attachMedia'.toJS, _video);
    }
  }

  Future<bool> _openDash(String uri, int generation) async {
    final dashjs = await _engineLoader.load(_dashBundle);
    if (!_isCurrentMediaGeneration(generation)) return false;
    final mediaPlayerFactory = dashjs.getProperty<JSFunction>(
      'MediaPlayer'.toJS,
    );
    final mediaPlayer = mediaPlayerFactory.callAsFunction(dashjs) as JSObject;
    final player = mediaPlayer.callMethod<JSObject>('create'.toJS);
    _engine = player;

    _bindEngineEvent(player, 'error'.toJS, (event, data) {
      // dash.js has no fatal/recoverable flag: DashJSError is {code, message,
      // data} (see dash.js issue #4874), and by the time the error event fires
      // the internal download retries and decode recovery are exhausted, so
      // surface every event. The payload is { error: DashJSError }; the
      // message lives on the nested error object, the event object itself
      // carries none.
      final engineError = _asObject(
        _asObject(data)?.getProperty<JSAny?>('error'.toJS),
      );
      final errorCode = _readInt(engineError, 'code');
      final errorMessage = _readString(engineError, 'message');
      final message = <String>{
        if (errorCode != null) 'dash error $errorCode',
        ?errorMessage,
      }.join(': ');
      reportOpenError(
        PlatformException(
          code: 'dash_engine_error',
          message: message.isEmpty
              ? 'The DASH engine reported an error.'
              : message,
        ),
        StackTrace.current,
      );
    }, singleArgument: true);
    _bindEngineEvent(
      player,
      'streamInitialized'.toJS,
      (_, _) => _refreshDashTracks(),
      singleArgument: true,
    );
    _bindEngineEvent(
      player,
      'representationSwitch'.toJS,
      (_, _) => _refreshDashTracks(),
      singleArgument: true,
    );
    _bindEngineEvent(player, 'trackChangeRendered'.toJS, (_, _) {
      _applyPendingDashVideoRepresentation();
      _refreshDashTracks();
    }, singleArgument: true);
    // Keep live streams on the local clock. The default UTC synchronization
    // periodically requests an external time service (time.akamai.com), which
    // is slow or blocked in some regions and delays live startup behind
    // synchronization timeouts; device clocks are NTP-aligned in practice.
    player.callMethod<JSAny?>(
      'updateSettings'.toJS,
      <String, Object?>{
        'streaming': {
          'utcSynchronization': {'enabled': false},
        },
      }.jsify(),
    );
    player.callMethod<JSAny?>('initialize'.toJS, _video, uri.toJS, false.toJS);
    return true;
  }

  Future<bool> _openMpegTs(
    String uri,
    WebPlaybackTransport transport,
    int generation,
    bool isLive,
  ) async {
    final mpegts = await _engineLoader.load(_mpegTsBundle);
    if (!_isCurrentMediaGeneration(generation)) return false;
    final supported = mpegts.callMethod<JSBoolean>('isSupported'.toJS);
    if (!supported.toDart) {
      throw PlatformException(
        code: 'mpegts_mse_unsupported',
        message: 'mpegts.js cannot initialize in this browser.',
      );
    }
    // isLive has no manifest to autodetect from (unlike HLS/DASH): without it
    // mpegts.js treats the stream as VOD — the loader's lazy-load suspend
    // window stays active (which stalls a live stream once the tail is
    // reached), EARLY_EOF takes the VOD byte-range reconnect path instead of
    // the live one, and the remuxer never accumulates live bookkeeping.
    // SourceBuffer cleanup needs no isLive here because
    // autoCleanupSourceBuffer is set explicitly below. Live and VOD FLV URLs
    // are indistinguishable, so the room passes the entry's live flag along.
    final mediaDataSource = <String, Object?>{
      'type': transport == WebPlaybackTransport.flv ? 'flv' : 'mpegts',
      'url': uri,
      if (isLive) 'isLive': true,
    }.jsify();
    final config = <String, Object?>{
      'enableWorker': true,
      'lazyLoad': true,
      'autoCleanupSourceBuffer': true,
    }.jsify();
    final player = mpegts.callMethod<JSObject>(
      'createPlayer'.toJS,
      mediaDataSource,
      config,
    );
    _engine = player;

    final events = mpegts.getProperty<JSObject>('Events'.toJS);
    if (events.has('ERROR')) {
      _bindEngineError(
        player,
        events.getProperty<JSAny>('ERROR'.toJS),
        code: 'mpegts_engine_error',
      );
    }
    player.callMethod<JSAny?>('attachMediaElement'.toJS, _video);
    player.callMethod<JSAny?>('load'.toJS);
    return true;
  }

  void _reportHlsFatal(JSAny? data, {int? statusCode}) {
    final details = _readString(data, 'details');
    final type = _readString(data, 'type');
    final message = <String>{
      ?type,
      ?details,
      if (statusCode != null) 'http $statusCode',
    }.join(': ');
    reportOpenError(
      PlatformException(
        code: 'hls_engine_error',
        message: message.isEmpty
            ? 'The HLS engine reported a fatal error.'
            : message,
      ),
      StackTrace.current,
    );
  }

  void _bindEngineError(
    JSObject engine,
    JSAny eventName, {
    required String code,
    bool fatalOnly = false,
    bool singleArgument = false,
  }) {
    _bindEngineEvent(engine, eventName, (event, data) {
      if (fatalOnly && _readBool(data, 'fatal') != true) return;
      final details = _readString(data, 'details');
      final type = _readString(data, 'type');
      final error = _readString(data, 'error');
      final message = <String>{
        ?type,
        ?details,
        ?error,
        ?_readScalarString(event),
        ?_readScalarString(data),
      }.join(': ');
      reportOpenError(
        PlatformException(
          code: code,
          message: message.isEmpty
              ? 'The media engine reported an error.'
              : message,
        ),
        StackTrace.current,
      );
    }, singleArgument: singleArgument);
  }

  void _bindEngineEvent(
    JSObject engine,
    JSAny eventName,
    void Function(JSAny? event, JSAny? data) callback, {
    bool singleArgument = false,
  }) {
    final generation = _mediaGeneration;
    void dispatch(JSAny? event, JSAny? data) {
      if (_isCurrentMediaGeneration(generation) && identical(_engine, engine)) {
        callback(event, data);
      }
    }

    final jsCallback = singleArgument
        ? ((JSAny? data) => dispatch(null, data)).toJS
        : dispatch.toJS;
    _engineCallbacks.add(jsCallback);
    engine.callMethod<JSAny?>('on'.toJS, eventName, jsCallback);
  }

  // HLS.js numbers tracks by array position. A compatible rendition can
  // have fewer tracks, so use the original track number when available.
  String _subtitleId(JSObject track, int index) {
    final source = _readString(track, 'url');
    final uri = source == null ? null : Uri.tryParse(source);
    final match = uri == null ? null : _textTrack.firstMatch(uri.path);
    return match == null ? 'hls:$index' : 'mkv:${match[1]}';
  }

  @override
  List<EmbeddedSubtitleTrack> get embeddedSubtitleTracks {
    if (!_mkvHls || _engineKind != WebPlaybackEngine.hlsJs) return const [];
    final tracks = _readObjectArray(_engine, 'subtitleTracks');
    return [
      for (final (index, track) in tracks.indexed)
        EmbeddedSubtitleTrack(
          id: _subtitleId(track, index),
          label:
              _readString(track, 'name') ??
              _readString(track, 'lang') ??
              '${index + 1}',
        ),
    ];
  }

  @override
  String? get selectedEmbeddedSubtitleTrackId {
    if (!_mkvHls || _engineKind != WebPlaybackEngine.hlsJs) return null;
    final selected = _readInt(_engine, 'subtitleTrack') ?? -1;
    final tracks = embeddedSubtitleTracks;
    return selected < 0 || selected >= tracks.length
        ? null
        : tracks[selected].id;
  }

  @override
  void selectEmbeddedSubtitleTrack(String? trackId) {
    final hls = _engine;
    if (!_mkvHls || hls == null || _engineKind != WebPlaybackEngine.hlsJs) {
      return;
    }
    final index = embeddedSubtitleTracks.indexWhere((t) => t.id == trackId);
    if (trackId != null && index < 0) return;
    _subtitleChoice = (id: trackId);
    hls.setProperty('subtitleDisplay'.toJS, (index >= 0).toJS);
    hls.setProperty('subtitleTrack'.toJS, index.toJS);
    if (index >= 0 && _video.paused) _refreshPausedSubtitles();
  }

  // Chromium may retain an empty activeCues list when a previously loaded
  // track is re-enabled while paused. Reinsert only the current cues. A
  // seek here would also trigger the room's playback synchronization loop.
  void _refreshPausedSubtitles() {
    final tracks = _video.textTracks;
    for (var i = 0; i < tracks.length; i++) {
      final track = tracks.getProperty<web.TextTrack?>(i.toJS);
      if (track == null ||
          track.kind != 'subtitles' ||
          track.mode != 'showing' ||
          (track.activeCues?.length ?? 0) > 0) {
        continue;
      }
      final cues = track.cues;
      if (cues == null) continue;
      final position = _video.currentTime;
      final current = <web.TextTrackCue>[];
      for (var j = 0; j < cues.length; j++) {
        final cue = cues.getProperty<web.TextTrackCue?>(j.toJS);
        if (cue == null || cue.startTime > position) break;
        if (cue.endTime > position) current.add(cue);
      }
      for (final cue in current) {
        track.removeCue(cue);
        track.addCue(cue);
      }
    }
  }

  void _refreshHlsTracks() {
    final hls = _engine;
    if (hls == null || _engineKind != WebPlaybackEngine.hlsJs) return;
    final levels = hls.getProperty<JSArray<JSObject>>('levels'.toJS).toDart;
    _tracks = [
      for (final (index, value) in levels.indexed)
        AdaptiveVideoTrackInfo(
          id: 'hls:$index',
          title: _readString(value, 'name'),
          width: _readInt(value, 'width'),
          height: _readInt(value, 'height'),
          fps: _readDouble(value, 'frameRate'),
          bitrate: _readInt(value, 'bitrate'),
          codec: _readString(value, 'videoCodec'),
        ),
    ];
    _selectedTrackId = hlsSelectedTrackId(
      manualLevel: _readInt(hls, 'manualLevel'),
    );
    _emitAdaptiveTracks();
  }

  void _refreshDashTracks() {
    final player = _engine;
    if (player == null || _engineKind != WebPlaybackEngine.dashJs) return;
    _dashRepresentationIds.clear();
    _dashVideoTrackObjects.clear();
    final videoTracks = player
        .callMethod<JSArray<JSObject>>('getTracksFor'.toJS, 'video'.toJS)
        .toDart;
    final nextVideoTracks = <AdaptiveVideoTrackInfo>[];
    for (final (trackIndex, track) in videoTracks.indexed) {
      final adaptationId = _dashAdaptationId(track, trackIndex);
      final codec = _readDashCodec(track);
      final title = _readDashLabel(track) ?? codec ?? adaptationId;
      final representations = _readObjectArray(track, 'bitrateList');
      for (final (representationIndex, representation)
          in representations.indexed) {
        final representationId =
            _readString(representation, 'id') ??
            '$adaptationId-$representationIndex';
        final trackId = _dashTrackId(adaptationId, representationId);
        _dashRepresentationIds[trackId] = representationId;
        _dashVideoTrackObjects[trackId] = track;
        nextVideoTracks.add(
          AdaptiveVideoTrackInfo(
            id: trackId,
            title: title,
            width: _readInt(representation, 'width'),
            height: _readInt(representation, 'height'),
            fps:
                _readDouble(representation, 'frameRate') ??
                _readDouble(track, 'frameRate'),
            bitrate:
                _readInt(representation, 'bitrate') ??
                _readInt(representation, 'bandwidth'),
            codec: codec ?? _readDashCodec(representation),
          ),
        );
      }
    }
    _tracks = nextVideoTracks;

    final currentVideoTrack = player.callMethod<JSObject?>(
      'getCurrentTrackFor'.toJS,
      'video'.toJS,
    );
    final currentVideoAdaptationId = _readString(currentVideoTrack, 'id');
    if (_dashAutomaticSelection && _dashAutomaticVideoAdaptationId == null) {
      _dashAutomaticVideoAdaptationId = currentVideoAdaptationId;
    }

    _dashAudioTrackObjects.clear();
    final audioTracks = player
        .callMethod<JSArray<JSObject>>('getTracksFor'.toJS, 'audio'.toJS)
        .toDart;
    _audioTracks = [
      for (final (index, track) in audioTracks.indexed)
        _dashAudioTrackInfo(track, index),
    ];
    for (final (index, track) in audioTracks.indexed) {
      _dashAudioTrackObjects[_dashAudioTrackId(
            _dashAdaptationId(track, index),
          )] =
          track;
    }

    if (_dashAutomaticSelection) {
      _selectedTrackId = 'auto';
    } else {
      final current = player.callMethod<JSObject?>(
        'getCurrentRepresentationForType'.toJS,
        'video'.toJS,
      );
      final currentId = _readString(current, 'id');
      _selectedTrackId =
          _dashRepresentationIds.entries
              .where(
                (entry) =>
                    entry.value == currentId &&
                    _readString(_dashVideoTrackObjects[entry.key], 'id') ==
                        currentVideoAdaptationId,
              )
              .map((entry) => entry.key)
              .firstOrNull ??
          'auto';
    }
    final currentAudio = player.callMethod<JSObject?>(
      'getCurrentTrackFor'.toJS,
      'audio'.toJS,
    );
    final currentAudioId = _readString(currentAudio, 'id');
    _selectedAudioTrackId =
        _dashAudioTrackObjects.entries
            .where((entry) => _readString(entry.value, 'id') == currentAudioId)
            .map((entry) => entry.key)
            .firstOrNull ??
        'auto';
    _emitAdaptiveTracks();
    _emitAdaptiveAudioTracks();
  }

  String _dashTrackId(String adaptationId, String representationId) =>
      'dash:$adaptationId:$representationId';

  String _dashAudioTrackId(String adaptationId) => 'dash-audio:$adaptationId';

  AdaptiveAudioTrackInfo _dashAudioTrackInfo(JSObject track, int index) {
    final adaptationId = _dashAdaptationId(track, index);
    final representations = _readObjectArray(track, 'bitrateList');
    final representation = representations.firstOrNull;
    return AdaptiveAudioTrackInfo(
      id: _dashAudioTrackId(adaptationId),
      title: _readDashLabel(track) ?? _readDashCodec(track) ?? adaptationId,
      language: _readString(track, 'lang'),
      bitrate: representation == null
          ? null
          : _readInt(representation, 'bitrate') ??
                _readInt(representation, 'bandwidth'),
      codec:
          _readDashCodec(track) ??
          (representation == null ? null : _readDashCodec(representation)),
      channels: _readDashAudioChannels(track),
      sampleRate:
          _readInt(track, 'audioSamplingRate') ??
          (representation == null
              ? null
              : _readInt(representation, 'audioSamplingRate')),
    );
  }

  @override
  Future<void> selectAdaptiveVideoTrack(String trackId) async {
    final engine = _engine;
    if (engine == null) return;
    if (_engineKind == WebPlaybackEngine.hlsJs) {
      final level = trackId == 'auto'
          ? -1
          : int.tryParse(trackId.replaceFirst('hls:', ''));
      if (level == null || level >= _tracks.length) return;
      engine.setProperty('currentLevel'.toJS, level.toJS);
      _selectedTrackId = trackId;
      _emitAdaptiveTracks();
      return;
    }
    if (_engineKind == WebPlaybackEngine.dashJs) {
      final representationId = _dashRepresentationIds[trackId];
      if (trackId != 'auto' && representationId == null) return;
      _dashAutomaticSelection = trackId == 'auto';
      engine.callMethod<JSAny?>(
        'updateSettings'.toJS,
        <String, Object?>{
          'streaming': {
            'abr': {
              'autoSwitchBitrate': {'video': _dashAutomaticSelection},
            },
          },
        }.jsify(),
      );
      if (trackId == 'auto') {
        _pendingDashVideoTrackId = null;
        final automaticTrack = _dashVideoTrackObjects.values
            .where(
              (track) =>
                  _readString(track, 'id') == _dashAutomaticVideoAdaptationId,
            )
            .firstOrNull;
        final currentTrack = engine.callMethod<JSObject?>(
          'getCurrentTrackFor'.toJS,
          'video'.toJS,
        );
        if (automaticTrack != null &&
            _readString(automaticTrack, 'id') !=
                _readString(currentTrack, 'id')) {
          engine.callMethod<JSAny?>('setCurrentTrack'.toJS, automaticTrack);
        }
      }
      if (representationId != null) {
        final targetTrack = _dashVideoTrackObjects[trackId];
        final currentTrack = engine.callMethod<JSObject?>(
          'getCurrentTrackFor'.toJS,
          'video'.toJS,
        );
        if (targetTrack != null &&
            _readString(targetTrack, 'id') != _readString(currentTrack, 'id')) {
          _pendingDashVideoTrackId = trackId;
          engine.callMethod<JSAny?>('setCurrentTrack'.toJS, targetTrack);
        } else {
          _setDashVideoRepresentation(engine, representationId);
        }
      }
      _selectedTrackId = trackId;
      _emitAdaptiveTracks();
    }
  }

  void _applyPendingDashVideoRepresentation() {
    final player = _engine;
    final trackId = _pendingDashVideoTrackId;
    if (player == null || trackId == null) return;
    final targetTrack = _dashVideoTrackObjects[trackId];
    final currentTrack = player.callMethod<JSObject?>(
      'getCurrentTrackFor'.toJS,
      'video'.toJS,
    );
    if (targetTrack == null ||
        _readString(targetTrack, 'id') != _readString(currentTrack, 'id')) {
      return;
    }
    final representationId = _dashRepresentationIds[trackId];
    if (representationId == null) return;
    _pendingDashVideoTrackId = null;
    _setDashVideoRepresentation(player, representationId);
  }

  void _setDashVideoRepresentation(JSObject player, String representationId) {
    player.callMethod<JSAny?>(
      'setRepresentationForTypeById'.toJS,
      'video'.toJS,
      representationId.toJS,
      true.toJS,
    );
  }

  @override
  Future<void> selectAdaptiveAudioTrack(String trackId) async {
    final engine = _engine;
    if (engine == null || _engineKind != WebPlaybackEngine.dashJs) return;
    final track = _dashAudioTrackObjects[trackId];
    if (track == null) return;
    engine.callMethod<JSAny?>('setCurrentTrack'.toJS, track);
    _selectedAudioTrackId = trackId;
    _emitAdaptiveAudioTracks();
  }

  AdaptiveVideoTrackSnapshot get _adaptiveTrackSnapshot =>
      AdaptiveVideoTrackSnapshot(
        tracks: _tracks,
        selectedTrackId: _selectedTrackId,
      );

  AdaptiveAudioTrackSnapshot get _adaptiveAudioTrackSnapshot =>
      AdaptiveAudioTrackSnapshot(
        tracks: _audioTracks,
        selectedTrackId: _selectedAudioTrackId,
        automaticSelectionAvailable: false,
      );

  void _emitAdaptiveTracks() {
    if (!_disposed && !_adaptiveTracks.isClosed) {
      _adaptiveTracks.add(_adaptiveTrackSnapshot);
    }
  }

  void _emitAdaptiveAudioTracks() {
    if (!_disposed && !_adaptiveAudioTracks.isClosed) {
      _adaptiveAudioTracks.add(_adaptiveAudioTrackSnapshot);
    }
  }

  void _clearThaw() {
    _thaw = null;
    _thawCheck?.cancel();
    _thawCheck = null;
  }

  // Chrome can acknowledge play() in a resumed but still hidden tab and
  // leave a buffered decoder motionless after it becomes visible. Check
  // once after a real freeze. Never infer this from an ordinary tab switch.
  void _checkThaw(web.Event _) {
    if (web.document.hidden) {
      _clearThaw();
      return;
    }
    final check = _thaw == _Thaw.hiddenPlay || _thaw == _Thaw.waitingForIdle;
    _clearThaw();
    if (!check) return;
    final generation = _mediaGeneration;
    final video = _video;
    final seeking = video.seeking;
    bool eligible() =>
        _isCurrentMediaGeneration(generation) &&
        _initialized &&
        _reader != null &&
        video.isConnected &&
        !web.document.hidden &&
        web.document.fullscreenElement == null &&
        !_isPictureInPictureActive &&
        !_fullscreen.interactionPending &&
        video.error == null &&
        !video.paused &&
        !video.ended &&
        video.seeking == seeking &&
        video.playbackRate > 0 &&
        (seeking || video.readyState >= 3);
    if (!eligible()) return;
    // A seek started while hidden can also remain pending after the old
    // stream goes idle. Never interrupt a download or a subsequent seek.
    if (seeking && video.networkState != web.HTMLMediaElement.NETWORK_IDLE) {
      _thaw = _Thaw.waitingForIdle;
      return;
    }
    final time = video.currentTime;
    final frames = video.getVideoPlaybackQuality().totalVideoFrames;
    _thawCheck = Timer(const Duration(milliseconds: 800), () {
      _thawCheck = null;
      if (!eligible() ||
          video.currentTime != time ||
          video.getVideoPlaybackQuality().totalVideoFrames != frames) {
        return;
      }
      // The stream may have closed just before the freeze event.
      try {
        final stats = _reader!.callMethod<JSObject>('stats'.toJS);
        if (stats.getProperty<JSString>('mode'.toJS).toDart != 'ranges') {
          return;
        }
      } catch (_) {
        return;
      }
      if (seeking) {
        if (video.networkState == web.HTMLMediaElement.NETWORK_IDLE) {
          video.currentTime = time;
        }
        return;
      }
      final ranges = video.buffered;
      for (var i = 0; i < ranges.length; i++) {
        if (ranges.start(i) <= time && ranges.end(i) > time) {
          // Keep play intent unchanged. An ordinary seekTo deliberately
          // ignores this exact-position seek.
          video.currentTime = time;
          return;
        }
      }
    });
  }

  void _subscribeToMediaEvents() {
    _onEnterPictureInPicture = ((web.Event _) {
      _clearThaw();
      _emitPictureInPictureState(true);
    }).toJS;
    _onLeavePictureInPicture = ((web.Event _) {
      _emitPictureInPictureState(false);
    }).toJS;
    _video.addEventListener('enterpictureinpicture', _onEnterPictureInPicture);
    _video.addEventListener('leavepictureinpicture', _onLeavePictureInPicture);
    _subscriptions.addAll([
      const web.EventStreamProvider<web.Event>('freeze')
          .forTarget(web.document)
          .listen((event) {
            _clearThaw();
            if (event.isTrusted && _reader != null && _initialized) {
              _thaw = _Thaw.frozen;
            }
          }),
      const web.EventStreamProvider<web.Event>('resume')
          .forTarget(web.document)
          .listen((event) {
            if (event.isTrusted && _thaw == _Thaw.frozen) {
              _thaw = _Thaw.resumed;
            }
          }),
      web.document.onVisibilityChange.listen(_checkThaw),
      const web.EventStreamProvider<web.Event>('fullscreenchange')
          .forTarget(web.document)
          .listen((_) => _clearThaw()),
      _video.onSuspend.listen((event) {
        if (_thaw == _Thaw.waitingForIdle) _checkThaw(event);
      }),
      _video.onLoadedMetadata.listen((event) {
        // Hls.js may publish the manifest before it has selected a subtitle
        // group. Reapply the choice after a replacement decoder is ready.
        if (_subtitleChoice case final choice?) {
          selectEmbeddedSubtitleTrack(choice.id);
        }
        _notifyInitialized(event);
      }),
      _video.onLoadedData.listen(_refreshVideoOutput),
      const web.EventStreamProvider<web.Event>('resize')
          .forTarget(_video)
          .listen(_refreshVideoOutput),
      _video.onCanPlay.listen((event) {
        _refreshVideoOutput(event);
        _notifyInitialized(event);
        _setBuffering(false);
        // A paused startup can finish between throttled progress events.
        // It has no playing event to publish the newly playable fragment.
        if (_engineKind == WebPlaybackEngine.progressive &&
            _video.paused &&
            !_video.seeking &&
            _video.readyState >= 2) {
          _sendBufferingRanges();
        }
      }),
      _video.onCanPlayThrough.listen((_) => _setBuffering(false)),
      _video.onPlaying.listen((_) {
        _setBuffering(false);
        _sendBufferingRanges();
      }),
      // MediaSource can append fragments without a media progress event.
      _video.onTimeUpdate.listen((_) => _sampleBufferingRanges()),
      // A progressive seek may start a new byte range before "waiting"
      // fires. Defer clock corrections while that request is outstanding.
      _video.onSeeking.listen((_) {
        if (!web.document.hidden) _clearThaw();
        _onAdaptiveSeek?.call();
        if (_engineKind == WebPlaybackEngine.progressive &&
            _initialized &&
            _video.seeking &&
            _video.readyState < 3) {
          _setBuffering(true);
        }
      }),
      _video.onSeeked.listen((_) {
        if (!web.document.hidden) _clearThaw();
        if (_engineKind == WebPlaybackEngine.progressive &&
            !_video.seeking &&
            _video.readyState >= 2) {
          _setBuffering(false);
        }
      }),
      const web.EventStreamProvider<web.Event>('progress')
          .forTarget(_video)
          .listen((event) {
            if (_directMonitor != null) _directProgress++;
            if (!_initialized &&
                event.isTrusted &&
                _reader == null &&
                _engineKind == WebPlaybackEngine.progressive &&
                _video.networkState == web.HTMLMediaElement.NETWORK_LOADING &&
                _video.readyState == 0) {
              _nativeProgress++;
            }
            _sampleBufferingRanges();
          }),
      _video.onWaiting.listen((_) {
        _setBuffering(true);
        _sendBufferingRanges();
      }),
      _video.onStalled.listen((_) {
        // A network stall can occur while the player has plenty buffered.
        if (_video.readyState < 3) _setBuffering(true);
      }),
      _video.onPlay.listen((_) {
        if (_thaw == _Thaw.resumed && web.document.hidden) {
          _thaw = _Thaw.hiddenPlay;
        }
        _sendEvent(
          VideoEvent(
            eventType: VideoEventType.isPlayingStateUpdate,
            isPlaying: true,
          ),
        );
      }),
      _video.onPause.listen((_) {
        if (!web.document.hidden) _clearThaw();
        _sendEvent(
          VideoEvent(
            eventType: VideoEventType.isPlayingStateUpdate,
            isPlaying: false,
          ),
        );
      }),
      _video.onEnded.listen((_) {
        _setBuffering(false);
        _sendEvent(VideoEvent(eventType: VideoEventType.completed));
      }),
      _video.onError.listen((_) {
        if (_readerFailure != null) return;
        _setBuffering(false);
        final error = _video.error;
        // An element error without a MediaError is MSE pipeline noise (the
        // engines surface real failures through their own ERROR events; dash.js
        // itself guards the same null case), and MEDIA_ERR_ABORTED fires when
        // the source is swapped. Neither should tear the player down.
        if (error == null || error.code == 1) return;
        final retry = _retryWithoutHevc;
        if (retry != null && (error.code == 3 || error.code == 4)) {
          retry();
          return;
        }
        final original = _nativeRetry;
        if (_reader != null) {
          _releaseReader(failed: true);
          if (!_initialized && original != null && !_disposed) {
            _openNative(original);
            return;
          }
        }
        reportOpenError(
          PlatformException(
            code: switch (error.code) {
              2 => 'MEDIA_ERR_NETWORK',
              3 => 'MEDIA_ERR_DECODE',
              4 => 'MEDIA_ERR_SRC_NOT_SUPPORTED',
              _ => 'MEDIA_ERR_UNKNOWN',
            },
            message: error.message.isNotEmpty
                ? error.message
                : 'The browser could not play this media.',
          ),
          StackTrace.current,
        );
      }),
    ]);
  }

  void _emitPictureInPictureState(bool active) {
    if (!_disposed && !_pictureInPictureEvents.isClosed) {
      _pictureInPictureEvents.add(active);
    }
  }

  void _refreshVideoOutput(Object? _) {
    final delivery = _delivery;
    if (_disposed || delivery == null || _video.readyState < 2) return;
    final width = _video.videoWidth;
    final height = _video.videoHeight;
    if (width > 0 && height > 0) {
      videoOutput.value = (width: width, height: height, delivery: delivery);
    }
  }

  void _notifyInitialized(Object? _) {
    if (_disposed || _initialized || _readerFailure != null) return;
    if (_directMonitor != null &&
        (_video.videoWidth == 0 ||
            !_video.duration.isFinite ||
            _video.duration <= 0)) {
      return;
    }
    final duration = _video.duration.isFinite && _video.duration >= 0
        ? Duration(
            milliseconds: (_video.duration * Duration.millisecondsPerSecond)
                .round(),
          )
        : Duration.zero;
    // Audio-only media carries no video track, so videoWidth/Height stay
    // zero once metadata is loaded. Swallowing the event there left the
    // controller waiting for a video that never comes until the
    // initialization timeout tore the player down; report a zero size
    // instead, which is what the platform interface uses for audio.
    final size = Size(
      _video.videoWidth.toDouble(),
      _video.videoHeight.toDouble(),
    );
    _initializationTimeoutTimer?.cancel();
    _initializationTimeoutTimer = null;
    _initialized = true;
    _nativeRetry = null;
    _sendEvent(
      VideoEvent(
        eventType: VideoEventType.initialized,
        duration: duration,
        size: size,
      ),
    );
  }

  void _scheduleInitializationTimeout() {
    _initializationTimeoutTimer?.cancel();
    final timeout = Duration(seconds: _mkvHls ? 190 : 15);
    _initializationTimeoutTimer = Timer(timeout, () {
      if (_initialized || _disposed) return;
      reportOpenError(
        PlatformException(
          code: 'web_media_initialization_timeout',
          message: 'The browser did not receive playable video metadata.',
        ),
        StackTrace.current,
      );
    });
  }

  void _setBuffering(bool buffering) {
    if (_buffering == buffering) return;
    _buffering = buffering;
    _sendEvent(
      VideoEvent(
        eventType: buffering
            ? VideoEventType.bufferingStart
            : VideoEventType.bufferingEnd,
      ),
    );
  }

  void _sampleBufferingRanges() {
    if (_bufferSampleAge.isRunning &&
        _bufferSampleAge.elapsedMilliseconds < 750) {
      return;
    }
    _sendBufferingRanges();
  }

  void _sendBufferingRanges() {
    if (_disposed || !_initialized) return;
    _bufferSampleAge
      ..reset()
      ..start();
    final buffered = _video.buffered;
    final ranges = <DurationRange>[];
    for (var index = 0; index < buffered.length; index++) {
      ranges.add(
        DurationRange(
          Duration(
            milliseconds:
                (buffered.start(index) * Duration.millisecondsPerSecond)
                    .round(),
          ),
          Duration(
            milliseconds: (buffered.end(index) * Duration.millisecondsPerSecond)
                .round(),
          ),
        ),
      );
    }
    if (listEquals(ranges, _lastBuffered)) return;
    _lastBuffered = ranges;
    _sendEvent(
      VideoEvent(eventType: VideoEventType.bufferingUpdate, buffered: ranges),
    );
  }

  void _sendEvent(VideoEvent event) {
    if (!_disposed && !_events.isClosed) _events.add(event);
  }

  @override
  Future<void> play() async {
    final generation = _mediaGeneration;
    _fullscreen.playbackCommand(true);
    try {
      await _playback.play();
    } on PlatformException catch (error, stack) {
      if (!_isCurrentMediaGeneration(generation)) return;
      _fullscreen.playbackCommand(!_video.paused);
      if (_directMonitor == null) rethrow;
      if (error.code == 'NotAllowedError' || error.code == 'AbortError') {
        // Keep browser autoplay handling local to the controller.
        throw PlatformException(code: error.code);
      }
      reportOpenError(error, stack);
    }
  }

  @override
  Future<void> pause() async {
    _clearThaw();
    _fullscreen.playbackCommand(false);
    _playback.pause();
  }

  @override
  Future<void> setLooping(bool looping) async => _video.loop = looping;

  @override
  Future<void> setVolume(double volume) async {
    _video.muted = volume == 0;
    if (volume > 0) _video.volume = volume.clamp(0, 1);
  }

  @override
  Future<void> seekTo(Duration position) async {
    final seconds = position.inMilliseconds / Duration.millisecondsPerSecond;
    if ((_video.currentTime - seconds).abs() > 0.001) {
      _fullscreen.seekCommand(seconds);
      _video.currentTime = seconds;
    }
  }

  @override
  Future<void> setPlaybackSpeed(double speed) async {
    _video.playbackRate = speed;
  }

  @override
  Future<void> setWebOptions(VideoPlayerWebOptions options) async {
    _resetWebOptions();
    if (options.controls.enabled) {
      _video.controls = true;
      if (options.controls.controlsList.isNotEmpty) {
        _video.setAttribute('controlsList', options.controls.controlsList);
      }
      if (!options.controls.allowPictureInPicture) {
        _video.disablePictureInPicture = true;
      }
    }
    if (!options.allowContextMenu) {
      _onContextMenu = ((web.Event event) => event.preventDefault()).toJS;
      _video.addEventListener('contextmenu', _onContextMenu);
    }
    if (!options.allowRemotePlayback) _video.disableRemotePlayback = true;
    if (options.poster != null) _video.poster = options.poster.toString();
  }

  @override
  bool get supportsNativeFullscreen =>
      !_disposed && _initialized && _fullscreen.supported;

  @override
  bool get nativeFullscreenInteractionPending =>
      !_disposed && _fullscreen.interactionPending;

  @override
  bool enterNativeFullscreen({
    VoidCallback? onUnavailable,
    void Function(bool)? onPlaybackChanged,
    void Function(Duration)? onSeek,
    VoidCallback? onExit,
  }) =>
      !_disposed &&
      _initialized &&
      _fullscreen.enter(
        onUnavailable: onUnavailable,
        onPlaybackChanged: onPlaybackChanged,
        onSeek: onSeek,
        onExit: onExit,
      );

  @override
  Future<bool> enterPictureInPicture() async {
    if (_disposed ||
        !browserPictureInPictureAvailable ||
        _video.disablePictureInPicture ||
        _video.readyState == 0) {
      return false;
    }
    try {
      if (!_isPictureInPictureActive) {
        await _video.requestPictureInPicture().toDart;
      }
      _emitPictureInPictureState(true);
      return true;
    } on Object {
      return false;
    }
  }

  @override
  Future<void> exitPictureInPicture() async {
    if (_disposed || !_isPictureInPictureActive) return;
    try {
      await web.document.exitPictureInPicture().toDart;
    } on Object {
      return;
    } finally {
      _emitPictureInPictureState(false);
    }
  }

  void _resetWebOptions() {
    _video.controls = false;
    _video.removeAttribute('controlsList');
    _video.removeAttribute('disablePictureInPicture');
    if (_onContextMenu != null) {
      _video.removeEventListener('contextmenu', _onContextMenu);
      _onContextMenu = null;
    }
    _video.removeAttribute('disableRemotePlayback');
    _video.removeAttribute('poster');
  }

  @override
  Widget buildView() {
    if (_disposed) throw StateError('Video player has been disposed');
    return HtmlElementView(viewType: _viewType);
  }

  @override
  void reportOpenError(Object error, StackTrace stackTrace) {
    if (_disposed || _events.isClosed) return;
    _retryWithoutHevc = null;
    if (_directMonitor != null) {
      if (!_directMonitor!.isActive) return;
      _directMonitor?.cancel();
      // Browser errors may include a signed download URL.
      error = PlatformException(
        code: error is PlatformException ? error.code : 'direct_media_error',
        message: 'The direct media source is unavailable.',
      );
    }
    _initializationTimeoutTimer?.cancel();
    _initializationTimeoutTimer = null;
    _events.addError(
      error is PlatformException
          ? error
          : PlatformException(code: 'media_error', message: error.toString()),
      stackTrace,
    );
  }

  Future<void> _resetMedia() async {
    _canTryBrowserOriginal = false;
    _useManagedSource = false;
    _subtitleChoice = null;
    _delivery = null;
    videoOutput.value = null;
    _retryWithoutHevc = null;
    _releaseReader();
    _readerFailure = null;
    _fullscreen.reset();
    _directMonitor?.cancel();
    _directMonitor = null;
    _directProgress = 0;
    _nativeProgress = 0;
    _playback.pause();
    _initialized = false;
    _initializationTimeoutTimer?.cancel();
    _initializationTimeoutTimer = null;
    _buffering = false;
    _bufferSampleAge.stop();
    _lastBuffered = const [];
    _tracks = const [];
    _audioTracks = const [];
    _dashRepresentationIds.clear();
    _dashVideoTrackObjects.clear();
    _dashAudioTrackObjects.clear();
    _selectedTrackId = 'auto';
    _selectedAudioTrackId = 'auto';
    _dashAutomaticSelection = true;
    _dashAutomaticVideoAdaptationId = null;
    _pendingDashVideoTrackId = null;
    _emitAdaptiveTracks();
    _emitAdaptiveAudioTracks();
    final engine = _engine;
    final engineKind = _engineKind;
    _engine = null;
    _engineKind = null;
    _mkvHls = false;
    _onAdaptiveSeek = null;
    _updateSharpening();
    _engineCallbacks.clear();
    if (engine != null) {
      switch (engineKind) {
        case WebPlaybackEngine.dashJs:
          // destroy() (not reset()): a fresh player is created per playback,
          // and reset() leaves FactoryMaker singletons behind while destroy()
          // tears them down with the instance.
          engine.callMethod<JSAny?>('destroy'.toJS);
        case WebPlaybackEngine.mpegTsJs:
          if (engine.has('unload')) {
            engine.callMethod<JSAny?>('unload'.toJS);
          }
          if (engine.has('detachMediaElement')) {
            engine.callMethod<JSAny?>('detachMediaElement'.toJS);
          }
          engine.callMethod<JSAny?>('destroy'.toJS);
        case WebPlaybackEngine.hlsJs:
          engine.callMethod<JSAny?>('destroy'.toJS);
        case WebPlaybackEngine.progressive ||
            WebPlaybackEngine.nativeHls ||
            null:
          break;
      }
    }
    _restoreRemotePlayback();
    _video.removeAttribute('src');
    _video.load();
  }

  String _resolveMediaUri(String resource) {
    final uri = Uri.parse(resource);
    if (uri.scheme == 'asset') {
      final assetPath = uri.path.startsWith('/')
          ? uri.path.substring(1)
          : uri.path;
      return ui_web.assetManager.getAssetUrl(assetPath);
    }
    if (uri.scheme == 'file' || uri.scheme == 'content') {
      throw PlatformException(
        code: 'web_local_media_unsupported',
        message: 'Local file and content URIs are unavailable in the browser.',
      );
    }
    return resource;
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    final shouldExitPictureInPicture = _isPictureInPictureActive;
    _disposed = true;
    _playback.dispose();
    _mediaGeneration++;
    if (shouldExitPictureInPicture) {
      try {
        await web.document.exitPictureInPicture().toDart;
      } on Object {
        // Continue releasing the player when the browser rejects PiP exit.
      }
    }
    await _resetMedia();
    _resetWebOptions();
    if (_onEnterPictureInPicture != null) {
      _video.removeEventListener(
        'enterpictureinpicture',
        _onEnterPictureInPicture,
      );
      _onEnterPictureInPicture = null;
    }
    if (_onLeavePictureInPicture != null) {
      _video.removeEventListener(
        'leavepictureinpicture',
        _onLeavePictureInPicture,
      );
      _onLeavePictureInPicture = null;
    }
    await Future.wait(
      _subscriptions.map((subscription) => subscription.cancel()),
    );
    _subscriptions.clear();
    _video.remove();
    videoOutput.dispose();
    await _pictureInPictureEvents.close();
    await _adaptiveTracks.close();
    await _adaptiveAudioTracks.close();
    // A single-subscription controller nobody ever listened to never
    // completes its done future, so awaiting close() would hang teardown
    // forever; only the normal listened path gets the awaited close.
    if (_events.hasListener) {
      await _events.close();
    } else {
      _events.close();
    }
  }
}

int? _readInt(JSAny? value, String property) {
  final object = _asObject(value);
  final propertyValue = object?.getProperty<JSAny?>(property.toJS)?.dartify();
  return propertyValue is num ? propertyValue.round() : null;
}

double? _readDouble(JSAny? value, String property) {
  final object = _asObject(value);
  final propertyValue = object?.getProperty<JSAny?>(property.toJS)?.dartify();
  return propertyValue is num ? propertyValue.toDouble() : null;
}

String? _readString(JSAny? value, String property) {
  final object = _asObject(value);
  final propertyValue = object?.getProperty<JSAny?>(property.toJS)?.dartify();
  return propertyValue is String && propertyValue.isNotEmpty
      ? propertyValue
      : null;
}

List<JSObject> _readObjectArray(JSAny? value, String property) {
  final object = _asObject(value);
  final propertyValue = object?.getProperty<JSAny?>(property.toJS);
  if (propertyValue == null || !propertyValue.isA<JSArray>()) return const [];
  return (propertyValue as JSArray<JSAny?>).toDart.whereType<JSObject>().toList(
    growable: false,
  );
}

String _dashAdaptationId(JSObject track, int index) {
  return _readString(track, 'id') ??
      [
        _readString(track, 'type') ?? 'track',
        _readString(track, 'lang') ?? '',
        _readString(track, 'codec') ?? '',
        '$index',
      ].join(':');
}

String? _readDashLabel(JSObject track) {
  final direct = _readString(track, 'label');
  if (direct != null) return direct;
  for (final label in _readObjectArray(track, 'labels')) {
    final text = _readString(label, 'text') ?? _readString(label, 'label');
    if (text != null) return text;
  }
  return null;
}

String? _readDashCodec(JSObject value) {
  final raw = _readString(value, 'codec') ?? _readString(value, 'codecs');
  if (raw == null) return null;
  final match = RegExp(
    r'''codecs\s*=\s*["']?([^"';]+)''',
    caseSensitive: false,
  ).firstMatch(raw);
  final codecs = (match?.group(1) ?? raw).trim();
  if (codecs.isEmpty) return null;
  return codecs.split(',').first.trim();
}

int? _readDashAudioChannels(JSObject track) {
  for (final configuration in _readObjectArray(
    track,
    'audioChannelConfiguration',
  )) {
    final value =
        _readString(configuration, 'value') ??
        _readString(configuration, 'audioChannelValue');
    if (value == null) continue;
    final channels = int.tryParse(value);
    if (channels != null && channels > 0) return channels;
  }
  return _readInt(track, 'channels');
}

bool? _readBool(JSAny? value, String property) {
  final object = _asObject(value);
  final propertyValue = object?.getProperty<JSAny?>(property.toJS)?.dartify();
  return propertyValue is bool ? propertyValue : null;
}

JSObject? _asObject(JSAny? value) =>
    value?.isA<JSObject>() == true ? value as JSObject : null;

String? _readScalarString(JSAny? value) {
  final dartValue = value?.dartify();
  return dartValue is String && dartValue.isNotEmpty ? dartValue : null;
}
