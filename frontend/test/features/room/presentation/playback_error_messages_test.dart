import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/features/room/presentation/playback_error_messages.dart';
import 'package:synctv_app/l10n/app_localizations_en.dart';
import 'package:synctv_app/l10n/app_localizations_zh.dart';

void main() {
  final l10n = AppLocalizationsZh();

  test('recovery action is limited to connection failures in any locale', () {
    final failure = classifyPlaybackLoadFailure('Range headers timed out');
    expect(failure, PlaybackLoadFailure.connection);
    expect(failure.message(l10n), l10n.playbackConnectionFailed);
    final en = AppLocalizationsEn();
    expect(failure.message(en), en.playbackConnectionFailed);
    for (final item in {
      'HTTP 401 network timeout': PlaybackLoadFailure.authentication,
      'HTTP 403 connection failed': PlaybackLoadFailure.forbidden,
      'HTTP 404 failed to download': PlaybackLoadFailure.notFound,
      'HTTP 410 network timeout': PlaybackLoadFailure.notFound,
      'HTTP 429 network timeout': PlaybackLoadFailure.rateLimited,
      'Unsupported codec': PlaybackLoadFailure.unsupported,
      'Missing response': PlaybackLoadFailure.other,
    }.entries) {
      expect(classifyPlaybackLoadFailure(item.key), item.value);
    }
  });

  test('classifies DASH manifest download failures as connection errors', () {
    expect(
      playbackLoadErrorMessage(
        l10n,
        'manifestError: failed to download media format due to network error',
      ),
      l10n.playbackConnectionFailed,
    );
  });

  test('requires an explicit unsupported format or decode signal', () {
    expect(
      playbackLoadErrorMessage(l10n, 'invalid manifest format response'),
      l10n.playbackLoadFailed,
    );
    expect(
      playbackLoadErrorMessage(l10n, 'MEDIA_ERR_DECODE: unsupported codec'),
      l10n.playbackFormatUnsupported,
    );
    expect(
      playbackLoadErrorMessage(l10n, 'failed to load: unsupported codec'),
      l10n.playbackFormatUnsupported,
    );
  });
}
