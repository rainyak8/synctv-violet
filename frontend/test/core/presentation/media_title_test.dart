import 'package:flutter_test/flutter_test.dart';
import 'package:synctv_app/core/presentation/media_title.dart';

void main() {
  test('the home title and episode come from the same file name', () {
    const file =
        '午夜的倾心旋律.2026.S01E01.2160p.CR.WEBRip.HEVC.'
        '10bit.AAC.SRTx2-Group.mkv';
    final value = MediaTitle.forPreview(file)!;
    expect(value.title, '午夜的倾心旋律');
    expect(value.year, '2026');
    expect(value.episode, 'S01E01');
    expect(value.label, '午夜的倾心旋律 · 2026 · S01E01');
    expect(
      mediaDisplayTitle(file.replaceFirst('E01', 'E02')),
      '午夜的倾心旋律 · 2026 · S01E02',
    );
  });

  for (final entry in const {
    '星光 第2季 第12集 [1080p].mp4': '星光 · S02E12',
    '[字幕组] 星光 [03v2][1080P][HEVC].mkv': '星光 · E03',
    '[Group] The Long Night - 04 [WEB-DL].mkv': 'The Long Night · E04',
    'The.Long.Night.S02E07-E08.1080p.H.264.mkv': 'The Long Night · S02E07–E08',
    'Summer_Trip_(2025)_2160p.mp4': 'Summer Trip · 2025',
    'Another.Show.EP121.WEB-DL.mkv': 'Another Show · E121',
    'S01E09.mkv': 'S01E09',
    '1917.2019.2160p.mp4': '1917 · 2019',
    '2001.A.Space.Odyssey.1968.BluRay.mkv': '2001 A Space Odyssey · 1968',
    'Dr. Stone - Special.mp4': 'Dr. Stone - Special',
    '私藏 4K 电影夜': '私藏 4K 电影夜',
    '北极.2025.2160p.BluRay.x265': '北极 · 2025',
    '1984.mkv': '1984',
    '我们的夏天 · 03': '我们的夏天 · 03',
    'The Matrix 2': 'The Matrix 2',
    '': '',
  }.entries) {
    test('display ${entry.key}', () {
      expect(mediaDisplayTitle(entry.key), entry.value);
    });
  }

  test('untrusted provider locators are not home screen titles', () {
    for (final value in [
      null,
      '',
      '  ',
      'a/b.mp4',
      r'C:\media\movie.mkv',
      'movie?key=example',
      'https://example.test/film',
    ]) {
      expect(MediaTitle.forPreview(value), isNull);
    }
  });
}
