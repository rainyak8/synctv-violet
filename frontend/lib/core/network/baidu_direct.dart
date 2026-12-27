bool isOpenListPlaybackSource(String source) => false;

class BaiduDirectSession {
  void recordFailure({required bool mkv, bool denied = false}) {}
  void recordSuccess({required bool mkv}) {}
  void beginPlayback({required bool mkv}) {}
  void observePosition(Duration position) {}
  bool retryAfterError() => false;
  void reset() {}
  void cancel() {}
  void dispose() {}
}

Future<({Uri uri, String format})?> lookupBaiduDirect(
  String source, {
  BaiduDirectSession? session,
}) async => null;
