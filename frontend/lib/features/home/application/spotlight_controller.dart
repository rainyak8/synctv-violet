import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' show ClientException;
import 'package:synctv_app/contracts/room_management_models.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/features/home/application/spotlight_session.dart';
import 'package:synctv_app/features/home/domain/spotlight_policy.dart';
import 'package:synctv_app/src/generated/proto/source_config.pbenum.dart'
    as source;

typedef SpotlightImage = ({ui.Image image, bool isPoster});
typedef _Target = ({String id, String playlist, String hash, String cursor});

/// One subscription and at most one decoded image per visible hero. No media
/// URLs, full playback responses or image data are retained across sessions.
class SpotlightController extends ChangeNotifier {
  SpotlightController(this.session, this.roomId, {this.onUnavailable});

  final SpotlightSession session;
  final String roomId;
  final PreviewFailureCallback? onUnavailable;
  StreamSubscription<PlaybackNotice>? _state;
  Future<void> Function()? _cancelRead;
  Timer? _debounce;
  Timer? _permissionCheck;
  Timer? _reconnect;
  _Target? _target;
  int? _mediaVersion;
  int? _rejectedGrant;
  int? _rejectedSample;
  int _reconnects = 0;
  int _retries = 0;
  String? _frameId;
  bool _checking = false;
  ui.Image? _pending;
  SpotlightImage? _image;
  int _revision = 0;
  bool _closed = false;

  SpotlightImage? get image => session.isCurrent() ? _image : null;

  // Discovery can be stale when a public room becomes private in the background.
  void start() => unawaited(_authorizeAndWatch());

  Future<bool> _hasAccess() =>
      session.checkAccess(roomId).timeout(const Duration(seconds: 8));

  bool _transient(Object error) =>
      error is TimeoutException ||
      error is ClientException ||
      error is PreviewUnavailable ||
      session.transientFailure?.call(error) == true;

  Future<void> _authorizeAndWatch() async {
    if (_closed || _checking || _state != null || !session.isCurrent()) return;
    _checking = true;
    try {
      if (await _hasAccess()) {
        _watch();
      } else {
        _denied();
      }
    } catch (error) {
      _transient(error) ? _scheduleReconnect() : _denied();
    } finally {
      _checking = false;
    }
  }

  void _watch() {
    if (_closed || _state != null || !session.isCurrent()) return;
    _state = session
        .watchState(roomId)
        .listen(
          _onState,
          onError: (Object error) =>
              _transient(error) ? _disconnected() : _denied(),
          onDone: _disconnected,
        );
    // A public card can become private without a playback event. Only a
    // displayed public image needs the lightweight checks between full reads.
    final visibility = session.checkPublicVisibility;
    final interval = Duration(seconds: visibility == null ? 45 : 15);
    _permissionCheck = Timer.periodic(interval, (timer) async {
      int? revision;
      try {
        if (visibility != null && timer.tick % 3 != 0) {
          if (_image == null) return;
          final visible = await visibility(roomId)
              .timeout(const Duration(seconds: 8));
          if (timer.isActive && (!visible || !session.isCurrent())) _denied();
          return;
        }
        final allowed = session.isCurrent() && await _hasAccess();
        if (!timer.isActive) return;
        if (!allowed || !session.isCurrent()) return _denied();
        _reconnects = 0;
        // A library item can be edited or restricted without changing its ID.
        final target = _target;
        if (_closed || target == null || _image == null) return;
        revision = _revision;
        final item = await _libraryItem(target);
        if (!_valid(revision)) return;
        if (item == null) {
          _clear();
        } else if (item.version != _mediaVersion) {
          _refresh();
        } else {
          final check = session.checkAlistStill;
          final frameId = _frameId;
          if (frameId == null || check == null) return;
          // A provider credential may be revoked without editing the entry.
          final access = await check(
            roomId,
            target.id,
            target.hash,
            frameId,
          ).timeout(const Duration(seconds: 8));
          if (!_valid(revision)) return;
          switch (access) {
            case StillAccess.current:
              return;
            case StillAccess.changed:
              _refresh();
            case StillAccess.denied:
              _clear(keepTarget: true);
          }
        }
      } catch (error) {
        if (timer.isActive && (revision == null || revision == _revision)) {
          _transient(error) ? _disconnected() : _denied();
        }
      }
    });
  }

  void _denied() {
    if (_closed) return;
    _stop();
    if (session.isCurrent()) onUnavailable?.call(roomId, PreviewFailure.denied);
  }

  void _disconnected() {
    if (_closed || _state == null) return;
    _stop();
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    if (_closed || !session.isCurrent()) return;
    // Offer this slot to another card after the short retries. If the
    // entire rail is offline, keep a slow retry on the two remaining cards.
    const delays = [10, 45, 120, 300, 600];
    final yieldSlot = _reconnects == 3;
    _reconnect = Timer(
      Duration(seconds: delays[_reconnects]),
      () => unawaited(_authorizeAndWatch()),
    );
    if (_reconnects < delays.length - 1) _reconnects++;
    if (yieldSlot) onUnavailable?.call(roomId, PreviewFailure.disconnected);
  }

  void _onState(PlaybackNotice event) {
    if (_closed) return;
    if (!session.isCurrent()) {
      _stop();
      return;
    }
    if (event is RoomResourceWatchFailed<SyncTvPlaybackStatus>) {
      isTemporaryPreviewStatus(event.code) ? _disconnected() : _denied();
      return;
    }
    if (event is! RoomResourceChanged<SyncTvPlaybackStatus>) return;
    final status = event.snapshot;
    if (status == null || !status.isPlaying || status.entry?.roomId != roomId) {
      _clear();
      return;
    }
    final dynamicItem = status.playingMediaId.isEmpty;
    if (dynamicItem
        ? session.alistStill == null || !hasAlistPlaybackTarget(status)
        : !isStaticMediaId(status.playingMediaId) ||
              status.entry?.id != status.playingMediaId ||
              !hasNoPlaybackTarget(status)) {
      _clear();
      return;
    }
    // Seeks and timing updates don't invalidate a representative still.
    final target = (
      id: dynamicItem ? status.playingPlaylistId : status.playingMediaId,
      playlist: status.playingPlaylistId,
      hash: dynamicItem ? status.targetHash : '',
      cursor: status.historyCursorId,
    );
    if (target == _target) return;
    _clear();
    _target = target;
    final revision = _revision;
    _debounce = Timer(
      const Duration(milliseconds: 180),
      () => unawaited(_load(target, revision)),
    );
  }

  void _refresh() {
    final target = _target;
    if (target == null || !session.isCurrent()) return;
    _clear();
    _target = target;
    unawaited(_load(target, _revision));
  }

  // Wait past the one-minute negative cache, then back off to one request
  // every ten minutes while this exact target remains visible and authorized.
  void _retry(int revision, {bool busy = false}) {
    if (!_valid(revision)) return;
    final delays = busy
        ? const [5, 15, 65, 130, 300, 600]
        : const [65, 130, 300, 600];
    final delay = delays[_retries.clamp(0, delays.length - 1)];
    if (_retries < delays.length - 1) _retries++;
    _debounce = Timer(Duration(seconds: delay), () async {
      if (!_valid(revision)) return;
      final bool allowed;
      try {
        allowed = await _hasAccess();
      } catch (error) {
        if (!_valid(revision)) return;
        if (_transient(error)) return _retry(revision);
        return _denied();
      }
      if (!_valid(revision)) return;
      if (!allowed) return _denied();
      await _load(_target!, revision);
    });
  }

  bool _valid(int revision) =>
      !_closed && revision == _revision && session.isCurrent();

  // A switch cancels both the one-shot playback watch and in-flight decoders.
  Future<T?> _first<T>(Stream<T> stream, {int seconds = 10}) async {
    final cursor = StreamIterator<T>(stream);
    final cancel = cursor.cancel;
    _cancelRead = cancel;
    try {
      if (await cursor.moveNext().timeout(Duration(seconds: seconds))) {
        return cursor.current;
      }
      return null;
    } finally {
      if (identical(_cancelRead, cancel)) _cancelRead = null;
      unawaited(cursor.cancel());
    }
  }

  Future<bool> _show(
    Stream<ui.Image> stream,
    int revision, {
    required bool poster,
  }) async {
    final pixels = await _first(stream, seconds: poster ? 10 : 19);
    return _display(pixels, revision, poster: poster);
  }

  Future<bool> _display(
    ui.Image? pixels,
    int revision, {
    required bool poster,
    String? frameId,
  }) async {
    if (pixels == null) return false;
    if (!_valid(revision)) {
      pixels.dispose();
      return false;
    }
    // Public visibility can change even after the server authorizes a frame,
    // while the response is in transit or the client is decoding the image.
    final visibility = session.checkPublicVisibility;
    if (visibility != null) {
      _pending = pixels;
      try {
        final visible = await visibility(roomId)
            .timeout(const Duration(seconds: 8));
        if (!_valid(revision)) return false;
        if (!visible) {
          _denied();
          return false;
        }
        _pending = null;
      } finally {
        if (identical(_pending, pixels)) {
          _pending = null;
          pixels.dispose();
        }
      }
    }
    _frameId = frameId;
    _image = (image: pixels, isPoster: poster);
    _debounce = Timer(const Duration(minutes: 45), _refresh);
    notifyListeners();
    return true;
  }

  Future<RoomMediaEntry?> _libraryItem(_Target target) async {
    const limit = Duration(seconds: 6);
    final id = target.id;
    if (target.hash.isNotEmpty) {
      final read = session.getPlaylist;
      if (read == null) return null;
      final playlist = await read(roomId, id).timeout(limit);
      return isPreviewablePlaylist(roomId, id, session.userId, playlist)
          ? playlist
          : null;
    }
    final media = await session.getMedia(roomId, id).timeout(limit);
    if (session.memberOnly &&
        media.sourceProvider != source.SourceProvider.SOURCE_PROVIDER_ALIST) {
      return null;
    }
    return isPreviewableMedia(roomId, id, media) ? media : null;
  }

  Future<void> _load(_Target target, int revision) async {
    if (!_valid(revision)) return;
    final id = target.id;
    try {
      // This authenticated read also checks the current viewer's library
      // access. A failure here must never trigger an alternate video request.
      final media = await _libraryItem(target);
      if (!_valid(revision) || media == null) {
        return;
      }
      _mediaVersion = media.version;
      final poster = libraryPosterUri(session.server, roomId, id, media);
      if (poster != null &&
          await _show(session.poster(poster), revision, poster: true)) {
        return;
      }
      if (!_valid(revision)) return;
      final still = session.still;
      final alist =
          media.sourceProvider == source.SourceProvider.SOURCE_PROVIDER_ALIST;
      if (still == null &&
          !(alist && session.alistStill != null) &&
          media.sourceProvider !=
              source.SourceProvider.SOURCE_PROVIDER_SYNOLOGY &&
          media.sourceProvider != source.SourceProvider.SOURCE_PROVIDER_FNOS) {
        return;
      }

      final event = await _first(
        session.watchPlayback(roomId).where((e) => e is! RoomResourceObserved),
      );
      if (!_valid(revision)) return;
      if (event == null) return _retry(revision, busy: true);
      if (event is RoomResourceWatchFailed<SyncTvPlaybackStatus> &&
          isTemporaryPreviewStatus(event.code)) {
        return _retry(revision, busy: true);
      }
      if (event is! RoomResourceChanged<SyncTvPlaybackStatus>) return;
      final entry = event.snapshot?.entry;
      if (entry == null || (entry.roomId == roomId && entry.id != id)) {
        return _retry(revision, busy: true);
      }
      if (entry is! RoomPlaybackEntry ||
          entry.sourceProvider != media.sourceProvider) {
        return;
      }
      final uri = roomFrameUri(
        session.server,
        roomId,
        id,
        entry,
        targetHash: target.hash,
      );
      if (alist && uri != null && isAlistStillSource(session.server, uri)) {
        final request = session.alistStill;
        if (request == null || uri.queryParameters['uid'] != session.userId) {
          return;
        }
        final frame = await _first(request(uri, target.hash), seconds: 19);
        if (!await _display(
          frame?.image,
          revision,
          poster: false,
          frameId: frame?.frameId,
        )) {
          _retry(revision);
        }
        return;
      }
      // Neither a private card nor a dynamic item may fall through to a
      // browser decoder or an unauthenticated image source.
      if (session.memberOnly || target.hash.isNotEmpty) return;
      // Some libraries supply poster metadata only during playback resolution.
      final resolvedPoster = libraryPosterUri(
        session.server,
        roomId,
        id,
        entry,
      );
      if (resolvedPoster != null &&
          resolvedPoster != poster &&
          await _show(session.poster(resolvedPoster), revision, poster: true)) {
        return;
      }
      if (!_valid(revision) || still == null) return;

      // Never pass Media.url or source config to a decoder. Only the validated
      // room-scoped playback resource may supply a representative opening frame.
      if (uri == null) return;
      // Keep only ephemeral equality keys. Authorization always comes from
      // the session. A renewed signature cannot repair the same video index.
      final sample = Object.hash(uri.path, media.version);
      if (uri.hashCode != _rejectedGrant && sample != _rejectedSample) {
        try {
          if (await _show(still(uri, 1), revision, poster: false)) return;
        } on VideoStillRejected catch (reason) {
          if (!_valid(revision)) return;
          if (reason == VideoStillRejected.grant) {
            _rejectedGrant = uri.hashCode;
          } else {
            _rejectedSample = sample;
          }
        }
      }
      // Back off before checking access, the library and the grant again.
      _retry(revision);
    } catch (error) {
      // Never log a signed URI or retry an explicit denial.
      if (_transient(error)) {
        _retry(revision, busy: error is PreviewUnavailable);
      }
    }
  }

  void _clear({bool keepTarget = false}) {
    _revision++;
    if (!keepTarget) _target = null;
    _mediaVersion = null;
    _rejectedGrant = null;
    _rejectedSample = null;
    _frameId = null;
    _retries = 0;
    _debounce?.cancel();
    unawaited(_cancelRead?.call());
    _cancelRead = null;
    _pending?.dispose();
    _pending = null;
    final previous = _image;
    _image = null;
    previous?.image.dispose();
    if (previous != null && !_closed) notifyListeners();
  }

  void _stop() {
    if (_closed) return;
    _reconnect?.cancel();
    _permissionCheck?.cancel();
    unawaited(_state?.cancel());
    _state = null;
    _clear();
  }

  @override
  void dispose() {
    _stop();
    _closed = true;
    super.dispose();
  }
}
