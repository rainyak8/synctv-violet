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

typedef _Target = ({
  String id,
  String playlist,
  String hash,
  String cursor,
  bool paused,
  bool stopped,
});

/// One subscription and at most one decoded image per visible hero. No media
/// URLs, full playback responses or image data are retained across sessions.
class SpotlightController extends ChangeNotifier {
  SpotlightController(
    this.session,
    this.roomId, {
    this.onUnavailable,
    this.onSettled,
  });

  final SpotlightSession session;
  final String roomId;
  final PreviewFailureCallback? onUnavailable;
  final VoidCallback? onSettled;
  StreamSubscription<PlaybackNotice>? _state;
  Future<void> Function()? _cancelRead;
  Timer? _debounce;
  Timer? _permissionCheck;
  Timer? _permissionDeadline;
  Timer? _reconnect;
  _Target? _target;
  int? _mediaVersion;
  int? _rejectedGrant;
  int? _rejectedSample;
  int _reconnects = 0;
  int _retries = 0;
  String? _frameId;
  String? _mediaName;
  bool _checking = false;
  ui.Image? _pending;
  ui.Image? _image;
  int _revision = 0;
  int? _playbackVersion;
  bool _closed = false;
  bool _settled = false;

  ui.Image? get image => session.isCurrent() ? _image : null;
  String? get mediaName => session.isCurrent() ? _mediaName : null;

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
    // A room can become private or lose a member without a playback event.
    final visibility = session.checkVisibility;
    final interval = Duration(seconds: visibility == null ? 45 : 15);
    _permissionCheck = Timer.periodic(interval, (timer) async {
      int? revision;
      // A room check can be followed by both a library and a provider read.
      // Bound the entire sequence before the next 15-second check is due.
      final deadline = Timer(const Duration(seconds: 12), () {
        if (timer.isActive && (revision == null || revision == _revision)) {
          _disconnected();
        }
      });
      _permissionDeadline = deadline;
      try {
        final light = visibility != null && timer.tick % 3 != 0;
        if (light) {
          if (_image == null && _mediaName == null) return;
          final visible = await visibility(roomId)
              .timeout(const Duration(seconds: 8));
          if (!timer.isActive) return;
          if (!visible || !session.isCurrent()) return _denied();
        } else {
          final allowed = session.isCurrent() && await _hasAccess();
          if (!timer.isActive) return;
          if (!allowed || !session.isCurrent()) return _denied();
          _reconnects = 0;
        }
        // A library item can be edited or restricted without changing its ID.
        final target = _target;
        if (_closed ||
            target == null ||
            (_image == null && _mediaName == null)) {
          return;
        }
        revision = _revision;
        if (target.stopped) {
          final check = session.checkStoppedStill;
          final frameId = _frameId;
          if (check == null) return _refresh();
          final access = await check(
            roomId,
            target.cursor,
            frameId,
          ).timeout(const Duration(seconds: 8));
          if (!_valid(revision)) return;
          switch (access) {
            case StillAccess.current:
              return;
            case StillAccess.changed:
              return _refresh();
            case StillAccess.denied:
              return _clear(keepTarget: true);
          }
        }
        final item = await _libraryItem(target);
        if (!_valid(revision)) return;
        if (item == null) {
          _clear();
        } else if (item.version != _mediaVersion) {
          _refresh();
        } else if (!light &&
            item.sourceProvider ==
                source.SourceProvider.SOURCE_PROVIDER_ALIST) {
          final check = session.checkAlistStill;
          final frameId = _frameId;
          if (check == null) return;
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
      } finally {
        deadline.cancel();
        if (identical(_permissionDeadline, deadline)) {
          _permissionDeadline = null;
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
    final version = status?.version;
    if (version != null && version > 0) {
      if (version < (_playbackVersion ?? 0)) return;
      _playbackVersion = version;
    }
    if (status != null &&
        session.stoppedStill != null &&
        stoppedAtHistoryCursor(status)) {
      _select((
        id: '',
        playlist: '',
        hash: '',
        cursor: status.historyCursorId,
        paused: true,
        stopped: true,
      ));
      return;
    }
    if (status == null ||
        !hasPreviewPlayback(status) ||
        status.entry?.roomId != roomId) {
      _clear();
      _settle(_revision);
      return;
    }
    final dynamicItem = status.playingMediaId.isEmpty;
    if (dynamicItem
        ? session.alistStill == null || !hasAlistPlaybackTarget(status)
        : !isStaticMediaId(status.playingMediaId) ||
              status.entry?.id != status.playingMediaId ||
              !hasNoPlaybackTarget(status)) {
      _clear();
      _settle(_revision);
      return;
    }
    // Seeks and timing updates don't invalidate a representative still.
    _select((
      id: dynamicItem ? status.playingPlaylistId : status.playingMediaId,
      playlist: status.playingPlaylistId,
      hash: dynamicItem ? status.targetHash : '',
      cursor: status.historyCursorId,
      paused: !status.isPlaying,
      stopped: false,
    ));
  }

  void _select(_Target target) {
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

  // Release a first-load slot once per controller. A superseded request
  // must not let later cards start while this one still has work to do.
  void _settle(int revision) {
    if (_settled || !_valid(revision)) return;
    _settled = true;
    onSettled?.call();
  }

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

  Future<bool> _display(
    ui.Image? pixels,
    int revision, {
    String? frameId,
    String? mediaName,
  }) async {
    final title = mediaName?.trim();
    if (pixels == null && (title == null || title.isEmpty)) return false;
    if (!_valid(revision)) {
      pixels?.dispose();
      return false;
    }
    // Membership and public visibility can change while authorized bytes
    // are in transit or decoding. Never publish private pixels or a title
    // until this last check completes for the same selection and account.
    final visibility = session.checkVisibility;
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
        if (pixels != null && identical(_pending, pixels)) {
          _pending = null;
          pixels.dispose();
        }
      }
    }
    _frameId = frameId;
    _mediaName = title != null && title.isNotEmpty ? title : null;
    _image = pixels;
    if (pixels != null) {
      _debounce = Timer(const Duration(minutes: 45), _refresh);
    }
    notifyListeners();
    return pixels != null;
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
    // Only the authenticated server-side still path verifies a paused
    // target against playback history. Never seek it in a browser instead.
    if ((session.memberOnly || target.paused) &&
        media.sourceProvider != source.SourceProvider.SOURCE_PROVIDER_ALIST) {
      return null;
    }
    return isPreviewableMedia(roomId, id, media) ? media : null;
  }

  Future<void> _load(_Target target, int revision) async {
    if (!_valid(revision)) return;
    final id = target.id;
    try {
      if (target.stopped) {
        final read = session.stoppedStill;
        if (read == null) return;
        final preview = await _first(read(roomId, target.cursor), seconds: 19);
        if (!await _display(
          preview?.frame?.image,
          revision,
          frameId: preview?.frame?.frameId,
          mediaName: preview?.title,
        )) {
          _retry(revision);
        }
        return;
      }
      // This authenticated read also checks the current viewer's library
      // access. A failure here must never trigger an alternate video request.
      final media = await _libraryItem(target);
      if (!_valid(revision) || media == null) {
        return;
      }
      _mediaVersion = media.version;
      final still = session.still;
      final alist =
          media.sourceProvider == source.SourceProvider.SOURCE_PROVIDER_ALIST;
      if (still == null && !(alist && session.alistStill != null)) return;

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
        final title = entry.name.trim().isNotEmpty
            ? entry.name
            : target.hash.isEmpty
            ? media.name
            : null;
        try {
          final frame = await _first(request(uri, target.hash), seconds: 19);
          if (frame != null &&
              await _display(
                frame.image,
                revision,
                frameId: frame.frameId,
                mediaName: title,
              )) {
            return;
          }
        } on AuthorizedEmptyStill {
          await _display(null, revision, mediaName: title);
        }
        _retry(revision);
        return;
      }
      if (session.memberOnly ||
          target.paused ||
          target.hash.isNotEmpty ||
          still == null) {
        return;
      }

      // Never pass Media.url or source config to a decoder. Only the validated
      // room-scoped playback resource may supply a representative opening frame.
      if (uri == null) return;
      // Keep only ephemeral equality keys. Authorization always comes from
      // the session. A renewed signature cannot repair the same video index.
      final sample = Object.hash(uri.path, media.version);
      if (uri.hashCode != _rejectedGrant && sample != _rejectedSample) {
        try {
          final pixels = await _first(still(uri, 1), seconds: 19);
          if (pixels != null &&
              await _display(pixels, revision, mediaName: entry.name)) {
            return;
          }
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
      } else if (_valid(revision)) {
        // A denied individual entry must disappear without blocking other
        // visible rooms or unsubscribing from subsequent episode changes.
        _clear(keepTarget: true);
        _settle(revision + 1);
      }
    } finally {
      _settle(revision);
    }
  }

  void _clear({bool keepTarget = false}) {
    final hadTitle = _mediaName != null;
    _revision++;
    if (!keepTarget) _target = null;
    _mediaVersion = null;
    _rejectedGrant = null;
    _rejectedSample = null;
    _frameId = null;
    _mediaName = null;
    _retries = 0;
    _debounce?.cancel();
    unawaited(_cancelRead?.call());
    _cancelRead = null;
    _pending?.dispose();
    _pending = null;
    final previous = _image;
    _image = null;
    previous?.dispose();
    if ((previous != null || hadTitle) && !_closed) notifyListeners();
  }

  void _stop() {
    if (_closed) return;
    _reconnect?.cancel();
    _permissionCheck?.cancel();
    _permissionDeadline?.cancel();
    unawaited(_state?.cancel());
    _state = null;
    _playbackVersion = null;
    _clear();
  }

  @override
  void dispose() {
    _stop();
    _closed = true;
    super.dispose();
  }
}
