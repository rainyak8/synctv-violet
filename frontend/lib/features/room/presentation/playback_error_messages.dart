import 'package:synctv_app/l10n/l10n.dart';

enum PlaybackLoadFailure {
  authentication,
  forbidden,
  notFound,
  rateLimited,
  connection,
  unsupported,
  other;

  String message(AppLocalizations l10n) => switch (this) {
    authentication => l10n.playbackAuthenticationRequired,
    forbidden => l10n.playbackAccessForbidden,
    notFound => l10n.playbackNotFound,
    rateLimited => l10n.playbackRateLimited,
    connection => l10n.playbackConnectionFailed,
    unsupported => l10n.playbackFormatUnsupported,
    other => l10n.playbackLoadFailed,
  };
}

String playbackLoadErrorMessage(AppLocalizations l10n, Object error) =>
    classifyPlaybackLoadFailure(error).message(l10n);

PlaybackLoadFailure classifyPlaybackLoadFailure(Object error) {
  final text = error.toString();
  final lower = text.toLowerCase();

  if (_containsStatus(lower, 401)) {
    return PlaybackLoadFailure.authentication;
  }
  if (_containsStatus(lower, 403)) {
    return PlaybackLoadFailure.forbidden;
  }
  if (_containsStatus(lower, 404) ||
      _containsStatus(lower, 410) ||
      lower.contains('not found')) {
    return PlaybackLoadFailure.notFound;
  }
  if (_containsStatus(lower, 429) || lower.contains('rate limit')) {
    return PlaybackLoadFailure.rateLimited;
  }
  if (lower.contains('timed out') ||
      lower.contains('timeout') ||
      lower.contains('network') ||
      lower.contains('connection') ||
      lower.contains('failed host lookup') ||
      lower.contains('manifesterror') ||
      lower.contains('downloaderror') ||
      lower.contains('failed to download') ||
      lower.contains('failed to load manifest') ||
      lower.contains('failed loading manifest')) {
    return PlaybackLoadFailure.connection;
  }
  if (lower.contains('unsupported') ||
      lower.contains('not supported') ||
      lower.contains('format not supported') ||
      lower.contains('codec') ||
      lower.contains('decode') ||
      lower.contains('media_err_src_not_supported')) {
    return PlaybackLoadFailure.unsupported;
  }

  return PlaybackLoadFailure.other;
}

bool _containsStatus(String text, int status) {
  final value = status.toString();
  return text.contains('http $value') ||
      text.contains('http status $value') ||
      text.contains('statuscode: $value') ||
      text.contains('status code $value') ||
      text.contains('status=$value') ||
      text.contains('response code: $value') ||
      text.contains('server returned $value');
}
