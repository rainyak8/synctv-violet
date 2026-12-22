import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:synctv_app/contracts/room_management_models.dart';
import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/features/home/application/spotlight_session.dart';
import 'package:synctv_app/features/home/domain/spotlight_policy.dart';
import 'package:synctv_app/src/generated/proto/source_config.pbenum.dart'
    as source;

typedef SpotlightImage = ({ui.Image image, bool isPoster});

/// One subscription and at most one decoded image per visible hero. No media
/// URLs, full playback responses or image data are retained across sessions.
class SpotlightController extends ChangeNotifier {
  SpotlightController(this.session, this.roomId);

  final SpotlightSession session;
  final String roomId;
  StreamSubscription<PlaybackNotice>? _state;
  Future<void> Function()? _cancelRead;
  Timer? _debounce;
  Timer? _permissionCheck;
  String? _mediaId;
  SpotlightImage? _image;
  int _revision = 0;
  bool _closed = false;

  SpotlightImage? get image => session.isCurrent() ? _image : null;

  void start() {
    if (_closed || _state != null || !session.isCurrent()) return;
    _state = session
        .watchState(roomId)
        .listen(_onState, onError: (_) => _stop(), onDone: _stop);
    _permissionCheck = Timer.periodic(const Duration(seconds: 45), (_) async {
      try {
        if (!session.isCurrent() ||
            !await session
                .checkAccess(roomId)
                .timeout(const Duration(seconds: 8))) {
          _stop();
        }
      } catch (_) {
        _stop();
      }
    });
  }

  void _onState(PlaybackNotice event) {
    if (_closed) return;
    if (!session.isCurrent() || event is RoomResourceWatchFailed) {
      _stop();
      return;
    }
    if (event is! RoomResourceChanged<SyncTvPlaybackStatus>) return;
    final status = event.snapshot;
    final id = status?.playingMediaId;
    if (status == null ||
        !status.isPlaying ||
        id == null ||
        !isStaticMediaId(id) ||
        status.entry?.roomId != roomId ||
        status.entry?.id != id ||
        status.targetHash.isNotEmpty ||
        status.entry?.hasPlaybackTarget == true) {
      _clear();
      return;
    }
    // Seeks and timing updates don't invalidate a representative still.
    if (id == _mediaId) return;
    _clear();
    _mediaId = id;
    final revision = _revision;
    _debounce = Timer(
      const Duration(milliseconds: 180),
      () => unawaited(_load(id, revision)),
    );
  }

  bool _valid(int revision) =>
      !_closed && revision == _revision && session.isCurrent();

  // A switch cancels both the one-shot playback watch and in-flight decoders.
  Future<T?> _first<T>(Stream<T> stream) async {
    final cursor = StreamIterator<T>(stream);
    final cancel = cursor.cancel;
    _cancelRead = cancel;
    try {
      if (await cursor.moveNext().timeout(const Duration(seconds: 10))) {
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
    final pixels = await _first(stream);
    if (pixels == null) return false;
    if (!_valid(revision)) {
      pixels.dispose();
      return false;
    }
    _image = (image: pixels, isPoster: poster);
    notifyListeners();
    return true;
  }

  Future<void> _load(String id, int revision) async {
    if (!_valid(revision)) return;
    try {
      // This authenticated read also checks the current viewer's library
      // access. A failure here must never trigger an alternate video request.
      final media = await session
          .getMedia(roomId, id)
          .timeout(const Duration(seconds: 6));
      if (!_valid(revision) || !isPreviewableMedia(roomId, id, media)) {
        return;
      }
      final poster = libraryPosterUri(session.server, roomId, id, media);
      if (poster != null &&
          await _show(session.poster(poster), revision, poster: true)) {
        return;
      }
      if (!_valid(revision)) return;
      final still = session.still;
      if (still == null &&
          media.sourceProvider !=
              source.SourceProvider.SOURCE_PROVIDER_SYNOLOGY &&
          media.sourceProvider != source.SourceProvider.SOURCE_PROVIDER_FNOS) {
        return;
      }

      final event = await _first(
        session.watchPlayback(roomId).where((e) => e is! RoomResourceObserved),
      );
      if (!_valid(revision) ||
          event is! RoomResourceChanged<SyncTvPlaybackStatus>) {
        return;
      }
      final entry = event.snapshot?.entry;
      if (entry is! RoomPlaybackEntry ||
          entry.sourceProvider != media.sourceProvider) {
        return;
      }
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
      final uri = roomFrameUri(session.server, roomId, id, entry);
      if (uri != null) await _show(still(uri, 1), revision, poster: false);
    } catch (_) {
      // An optional preview must not expose request URIs or disturb the room.
    }
  }

  void _clear() {
    _revision++;
    _mediaId = null;
    _debounce?.cancel();
    unawaited(_cancelRead?.call());
    _cancelRead = null;
    final previous = _image;
    _image = null;
    previous?.image.dispose();
    if (previous != null && !_closed) notifyListeners();
  }

  void _stop() {
    if (_closed) return;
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
