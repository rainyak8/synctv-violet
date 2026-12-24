bool isOpenListPlaybackSource(String source) => false;

class BaiduDirectSession {
  void recordFailure({required bool mkv}) {}
  void recordSuccess({required bool mkv}) {}
  void reset() {}
  void cancel() {}
  void dispose() {}
}

Future<({Uri uri, String format})?> lookupBaiduDirect(
  String source, {
  BaiduDirectSession? session,
}) async => null;
