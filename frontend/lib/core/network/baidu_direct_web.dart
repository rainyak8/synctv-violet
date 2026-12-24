import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

// Keep the signed inner path and query intact, including escaped characters.
final _source = RegExp(
  r'^(/api/violet-mkv/v1/(?:master|external)\.m3u8)?'
  r'(/api/playback-providers/[\w~-]+/alist/[\w~-]+/files/(direct|violet_mkv)/0)$',
);
final _signature = RegExp(r'^sig=[\w.%~-]+&uid=[\w.%~-]+&exp=\d{1,16}$');
final _downloadHost = RegExp(r'^(?:[a-z0-9-]+\.)+baidupcs\.com$');

bool isOpenListPlaybackSource(String source) => _probeUri(source) != null;

/// Only this viewer in this room backs off after repeated startup failures.
/// Keep MKV compatibility failures separate from ordinary files. Do not
/// retain file names, signed links or credentials between attempts.
class BaiduDirectSession {
  BaiduDirectSession({DateTime Function()? now}) : _now = now ?? DateTime.now {
    _online = web.EventStreamProviders.onlineEvent
        .forTarget(web.window)
        .listen((_) => reset());
  }

  static const _window = Duration(minutes: 2);
  final DateTime Function() _now;
  final _failures = <bool, ({DateTime at, int count})>{};
  late final StreamSubscription<web.Event> _online;
  web.AbortController? _pending;
  Duration? _lastPosition;
  Duration _progress = Duration.zero;
  DateTime? _lastRecovery;
  bool _stable = false;
  bool _mkv = false;

  int _recentFailures(bool mkv) {
    final last = _failures[mkv];
    if (last == null || _now().difference(last.at) >= _window) return 0;
    return last.count;
  }

  void recordFailure({required bool mkv}) {
    _failures[mkv] = (at: _now(), count: _recentFailures(mkv) + 1);
  }

  void recordSuccess({required bool mkv}) => _failures.remove(mkv);
  void reset() {
    _failures.clear();
    _lastRecovery = null;
  }

  void beginPlayback({required bool mkv}) {
    _mkv = mkv;
    _lastPosition = null;
    _progress = Duration.zero;
    _stable = false;
  }

  // loadedmetadata alone does not prove that the decoder can play the file.
  // Count short forward increments, not the initial offset or a large seek.
  void observePosition(Duration position) {
    if (_stable) return;
    final previous = _lastPosition;
    _lastPosition = position;
    if (previous == null) return;
    final step = position - previous;
    if (step <= Duration.zero || step > const Duration(seconds: 1)) return;
    _progress += step;
    if (_progress >= const Duration(seconds: 5)) {
      _stable = true;
      recordSuccess(mkv: _mkv);
    }
  }

  // A previously healthy direct path may have lost its connection or grant.
  // Resolve through the room again once. A second failure takes the proxy.
  bool retryAfterError() {
    if (!_stable) {
      recordFailure(mkv: _mkv);
      return false;
    }
    _stable = false;
    final now = _now();
    final last = _lastRecovery;
    if (last != null && now.difference(last) < _window) return false;
    _lastRecovery = now;
    return true;
  }

  void cancel() {
    _pending?.abort();
    _pending = null;
  }

  void dispose() {
    cancel();
    unawaited(_online.cancel());
  }
}

Uri? _probeUri(String source) {
  final uri = Uri.tryParse(source);
  if (uri == null ||
      !uri.isScheme('https') && !uri.isScheme('http') ||
      uri.host.isEmpty ||
      uri.origin != web.window.location.origin ||
      uri.userInfo.isNotEmpty ||
      uri.hasFragment ||
      !_signature.hasMatch(uri.query)) {
    return null;
  }
  final match = _source.firstMatch(uri.path);
  if (match == null || (match[1] != null) != (match[3] == 'violet_mkv')) {
    return null;
  }
  return uri.replace(path: match[2]);
}

/// Ask only the issuing server. The resulting per-file URL is local to this
/// player and must never replace a room entry, P2P resource or logged URL.
Future<({Uri uri, String format})?> lookupBaiduDirect(
  String source, {
  BaiduDirectSession? session,
}) async {
  session?.cancel();
  final probe = _probeUri(source);
  if (probe == null) return null;
  final mkv = probe.path.endsWith('/violet_mkv/0');
  if ((session?._recentFailures(mkv) ?? 0) >= 2) return null;
  final abort = web.AbortController();
  session?._pending = abort;
  final result = await _fetchDirect(probe, abort);
  if (session != null) {
    if (!identical(session._pending, abort)) return null;
    session._pending = null;
    if (result == null) session.recordFailure(mkv: mkv);
  }
  return result;
}

Future<({Uri uri, String format})?> _fetchDirect(
  Uri probe,
  web.AbortController abort,
) async {
  final deadline = Timer(const Duration(seconds: 3), () => abort.abort());
  try {
    final response = await web.window
        .fetch(
          probe.toString().toJS,
          web.RequestInit(
            headers: web.Headers()
              ..set('X-Violet-Direct', '1')
              ..set('Range', 'bytes=0-0'),
            mode: 'same-origin',
            redirect: 'error',
            credentials: 'omit',
            referrerPolicy: 'no-referrer',
            cache: 'no-store',
            signal: abort.signal,
          ),
        )
        .toDart;
    // Older servers may answer the Range request with the video itself.
    final type = response.headers.get('content-type')?.split(';').first;
    if (response.status != 200 ||
        response.redirected ||
        type?.trim().toLowerCase() != 'application/json' ||
        (int.tryParse(response.headers.get('content-length') ?? '') ?? 0) >
            16384) {
      return null;
    }
    final body = (await response.text().toDart).toDart;
    if (body.length > 16384 || abort.signal.aborted) return null;
    final data = jsonDecode(body);
    if (data is! Map || data['url'] is! String) return null;
    final format = data['format'];
    final download = Uri.tryParse(data['url'] as String);
    if (format is! String ||
        !const {'mp4', 'm4v', 'webm', 'mkv'}.contains(format) ||
        (probe.path.endsWith('/violet_mkv/0') && format != 'mkv') ||
        download == null ||
        !download.isScheme('https') ||
        download.port != 443 ||
        !_downloadHost.hasMatch(download.host) ||
        download.userInfo.isNotEmpty ||
        download.hasFragment ||
        download.queryParameters.keys.any(
          (key) => const {
            'access_token',
            'refresh_token',
            'cookie',
            'bduss',
          }.contains(key.toLowerCase()),
        )) {
      return null;
    }
    return (uri: download, format: format);
  } catch (_) {
    return null;
  } finally {
    deadline.cancel();
    abort.abort();
  }
}
