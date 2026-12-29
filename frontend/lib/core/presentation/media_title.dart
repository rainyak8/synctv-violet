/// A display label only. Playback, editing and access checks use the original
/// entry, including its full name, provider and ID.
class MediaTitle {
  const MediaTitle(this.title, {this.year, this.episode});

  final String title;
  final String? year;
  final String? episode;

  String get details => [?year, ?episode].join('  ·  ');
  String get label => [title, ?year, ?episode].join(' · ');

  static final _locator = RegExp(r'://|[?&][^=\s]+=|[\\/]');

  /// A provider may send a URL or a file path when the display name is
  /// missing. Never promote it to the home screen.
  static MediaTitle? forPreview(String? name) {
    if (name == null || name.trim().isEmpty || _locator.hasMatch(name)) {
      return null;
    }
    return MediaTitle.parse(name);
  }

  static final _extension = RegExp(
    r'\.(mkv|mp4|m4v|webm|mov|avi|ts|m2ts|flv|wmv|rmvb|mpg|mpeg)$',
    caseSensitive: false,
  );
  static final _technical = RegExp(
    r'[\s._\[(【-](?:\d{3,4}[pi]|[48]k|(?:3840|1920|1280)x\d+|'
    r'web[ ._-]?(?:dl|rip)|blu[ ._-]?ray|b[dr]rip|hdtv|remux|'
    r'[xh]\.?26[45]|hevc|avc|av1|hdr10\+?|10[ .-]?bit|aac|flac|dts|'
    r'(?:简繁?|繁简?)(?:日中|中字|英双语)|chs|cht)'
    r'(?=$|[\s.\]】)_-])',
    caseSensitive: false,
  );
  static final _number = RegExp(
    r'(?<![A-Za-z0-9])(?:s(\d{1,2})[ ._-]*)?ep?(\d{1,4})'
    r'(?:[-+~]e?(\d{1,4}))?(?![A-Za-z0-9])',
    caseSensitive: false,
  );
  static final _chinese = RegExp(
    r'(?:第\s*(\d{1,2})\s*季\s*)?第\s*(\d{1,4})\s*[集话話]',
  );
  static final _anime = RegExp(
    r'(?:\[(\d{1,3})(?:v\d)?\]| - (\d{1,3})(?:v\d)?)\s*$',
    caseSensitive: false,
  );
  static final _year = RegExp(r'[\s._(（\[]((?:19|20)\d{2})[)\]）]?$');
  static final _group = RegExp(r'^(?:\[[^\]]{1,60}\]|【[^】]{1,60}】)\s*');
  static final _trim = RegExp(r'[\s._\[(【-]+$');
  static final _space = RegExp(r'\s+');
  static final _separator = RegExp(r'_+|(?<!\d)\.|\.(?!\d)');

  factory MediaTitle.parse(String name) {
    final raw = name.trim();
    final file = _extension.hasMatch(raw);
    final stem = raw.replaceFirst(_extension, '');
    final technical = _technical.firstMatch(stem);
    // A single token such as "4K" can be part of a hand-written room label.
    if (!file &&
        (technical == null ||
            _technical.firstMatch(stem.substring(technical.end)) == null)) {
      return MediaTitle(raw);
    }

    String clean(String s) => s.replaceFirst(_trim, '').trimLeft();
    var title = clean(stem.substring(0, technical?.start));
    final number = _number.firstMatch(title) ?? _chinese.firstMatch(title);
    final anime = number == null ? _anime.firstMatch(title) : null;
    String? episode;
    String pad(String n) => n.padLeft(2, '0');
    if (number != null) {
      final season = number[1];
      final end = number.groupCount == 3 ? number[3] : null;
      episode = [
        if (season != null) 'S${pad(season)}',
        'E${pad(number[2]!)}',
        if (end != null) '–E${pad(end)}',
      ].join();
      title = clean(title.substring(0, number.start));
    } else if (anime != null) {
      episode = 'E${pad(anime[1] ?? anime[2]!)}';
      title = clean(title.substring(0, anime.start));
    }
    if (technical != null || episode != null) {
      final withoutGroup = title.replaceFirst(_group, '');
      if (withoutGroup.isNotEmpty) title = withoutGroup;
    }
    final year = _year.firstMatch(title);
    if (year != null && year.start > 0) {
      title = clean(title.substring(0, year.start));
    }
    // An episode-only filename is a valid label and needs no invented title.
    if (title.isEmpty) return MediaTitle(episode ?? raw);
    if (!title.contains(' ')) title = title.replaceAll(_separator, ' ');
    title = title.replaceAll(_space, ' ').trim();
    return MediaTitle(
      title.isEmpty ? raw : title,
      year: year != null && year.start > 0 ? year[1] : null,
      episode: episode,
    );
  }
}

String mediaDisplayTitle(String name) => MediaTitle.parse(name).label;
