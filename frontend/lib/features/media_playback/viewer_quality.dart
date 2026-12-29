import 'package:synctv_app/contracts/synctv_models.dart';
import 'package:synctv_app/core/network/signed_open_list_file.dart';

enum ViewerQuality { original, browserOriginal, adaptive, smooth, hd }

/// Lives on a single room screen. Neither the room entry nor the selected
/// provider route ever contains a rendition URL or a temporary download URL.
final class ViewerQualitySession {
  SignedOpenListFile? _file;
  ViewerQuality _selected = ViewerQuality.original;
  bool _embedded = false;

  ViewerQuality? get selected => _file == null ? null : _selected;
  bool get usingRendition => _selected != ViewerQuality.original;

  String? get renditionUrl {
    final file = _file;
    if (file == null || !usingRendition) return null;
    if (_selected == ViewerQuality.browserOriginal) {
      final master = _embedded ? 'master' : 'external';
      return '${file.origin}/api/violet-mkv/v1/hevc-$master.m3u8'
          '${file.pathAndQuery}';
    }
    final prefix = _embedded ? 'text-' : '';
    return '${file.origin}/api/violet-mkv/v1/$prefix${_selected.name}.m3u8'
        '${file.pathAndQuery}';
  }

  /// A renewed signature for the same attachment keeps the viewer's choice.
  /// Return true if an active or pending rendition must be torn down.
  bool update({
    required SyncTvPlaybackStatus? previous,
    required SyncTvPlaybackStatus next,
    required SignedOpenListFile? file,
  }) {
    final entry = next.entry;
    final format = entry?.selectedPlaybackUrlOption?.format ?? entry?.type;
    final supported =
        file != null &&
        entry != null &&
        entry.isAvailable &&
        !entry.live &&
        (file.mkv ||
            const {'mp4', 'm4v'}.contains(format?.trim().toLowerCase()));
    final changed =
        !supported ||
        previous == null ||
        !previous.hasSamePlaybackSource(next) ||
        previous.entry?.id != entry.id ||
        previous.entry?.playbackAttachmentIdentity !=
            entry.playbackAttachmentIdentity ||
        _file?.sameResource(file) != true;
    final dropRendition = changed && usingRendition;
    if (changed) _selected = ViewerQuality.original;
    _file = supported ? file : null;
    // Only the original Matroska master offers embedded subtitles. Keep
    // the external-document alias and ordinary MP4 playlists untouched.
    _embedded =
        supported &&
        file.mkv &&
        Uri.tryParse(entry.url)?.path
                .startsWith('/api/violet-mkv/v1/master.m3u8/') ==
            true;
    return dropRendition;
  }

  bool select(ViewerQuality quality) {
    if (_file == null || quality == _selected) return false;
    if (quality == ViewerQuality.browserOriginal && !_file!.mkv) return false;
    _selected = quality;
    return true;
  }

  /// Consume the failed choice before starting the retry. Subsequent errors
  /// on the original route must not restart the rendition. A denied grant
  /// cannot be recovered by sending it through another route.
  bool fallback(Object error) {
    if (!usingRendition) return false;
    if (_denied.hasMatch(error.toString())) {
      clear();
      return false;
    }
    return select(ViewerQuality.original);
  }

  static final _denied = RegExp(
    r'\bhttp (401|403|410)\b',
    caseSensitive: false,
  );

  void clear() {
    _file = null;
    _embedded = false;
    _selected = ViewerQuality.original;
  }
}
