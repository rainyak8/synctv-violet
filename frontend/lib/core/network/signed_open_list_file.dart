/// A file issued by the current site. Match the original text so that the
/// gateway can verify exactly the same path and query as the provider.
final class SignedOpenListFile {
  const SignedOpenListFile._(
    this.origin,
    this.pathAndQuery,
    this.mkv,
    this._identity,
  );

  final String origin;
  final String pathAndQuery;
  final bool mkv;
  final String _identity;

  bool sameResource(SignedOpenListFile other) =>
      origin == other.origin && _identity == other._identity;

  static final _source = RegExp(
    r'^(/api/violet-mkv/v1/(?:master|external)\.m3u8)?'
    r'(/api/playback-providers/[\w~-]+/alist/[\w~-]+/files/(direct|violet_mkv)/0)'
    r'\?sig=(?:[\w.~-]|%[\da-fA-F]{2})+&uid=((?:[\w.~-]|%[\da-fA-F]{2})+)&exp=\d{1,16}$',
  );

  static SignedOpenListFile? parse(String source, {required String origin}) {
    if ((!origin.startsWith('https://') && !origin.startsWith('http://')) ||
        !source.startsWith(origin)) {
      return null;
    }
    final match = _source.firstMatch(source.substring(origin.length));
    if (match == null) return null;
    final mkv = match[3] == 'violet_mkv';
    if ((match[1] != null) != mkv) return null;
    final start = origin.length + (match[1]?.length ?? 0);
    return SignedOpenListFile._(
      origin,
      source.substring(start),
      mkv,
      '${match[2]}?uid=${match[4]}',
    );
  }
}
