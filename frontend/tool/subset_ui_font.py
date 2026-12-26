"""Generate or check the Chinese UI font, including common room title glyphs."""

import argparse
import hashlib
import json
from pathlib import Path

from fontTools import subset
from fontTools.ttLib import TTFont

ROOT = Path(__file__).resolve().parent.parent
OUTPUT = ROOT / "assets/fonts/SyncTvUiCjk.ttf"
SOURCE_SHA256 = "a3041811a78c361b1de50f953c805e0244951c21c5bd412f7232ef0d899af0da"

# Room titles and playlist names come from the server, not app_zh.arb. Keep
# these common characters in the first paint even without remote fallback
# fonts. Use short representative phrases rather than embedding a CJK block.
TITLE_TEXT = (
    "百度网盘·私人影厅家庭影院放映室观影房周末电影夜朋友好友一起看"
    "每周今晚午夜专场剧场陪你看电影收藏夹共享空间测试大厅公共房间"
    "阿里云盘夸克迅雷天翼移动联通影视资源原画蓝光高清超清杜比字幕双语"
    "第一二三四五六七八九十百零季集上下部预告片花絮在线观看抢先版"
    "电影电视剧动画动漫综艺纪录片音乐体育直播演唱会科幻喜剧动作悬疑"
    "爱情恐怖剧情犯罪冒险战争奇幻经典国语粤语英语日语韩语简繁中字"
    "切至流畅图片压缩当前平台内嵌"
    "《》【】（）「」"
)


def ui_codepoints():
    messages = json.loads(
        (ROOT / "lib/l10n/app_zh.arb").read_text(encoding="utf-8")
    )
    localized = {
        ord(char)
        for key, message in messages.items()
        if not key.startswith("@") and isinstance(message, str)
        for char in message
        if char.isprintable()
    }
    return localized | set(map(ord, TITLE_TEXT))


def check_coverage(font, codepoints):
    missing = codepoints - font.getBestCmap().keys()
    if missing:
        formatted = ", ".join(f"U+{value:04X}" for value in sorted(missing))
        raise SystemExit(f"UI font is missing {formatted}; regenerate the subset.")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    mode = parser.add_mutually_exclusive_group(required=True)
    mode.add_argument("--source", type=Path, help="Pinned upstream variable TTF")
    mode.add_argument("--check", action="store_true")
    args = parser.parse_args()
    codepoints = ui_codepoints()
    if args.check:
        with TTFont(OUTPUT) as font:
            check_coverage(font, codepoints)
        print(f"UI font covers {len(codepoints)} UI and title codepoints.")
        return

    if hashlib.sha256(args.source.read_bytes()).hexdigest() != SOURCE_SHA256:
        raise SystemExit("Unexpected upstream font checksum.")
    with TTFont(args.source, recalcTimestamp=False) as font:
        check_coverage(font, codepoints)
        options = subset.Options()
        options.name_IDs = ["*"]
        options.name_legacy = True
        options.name_languages = ["*"]
        subsetter = subset.Subsetter(options=options)
        subsetter.populate(unicodes=codepoints)
        subsetter.subset(font)
        # Identify this modified subset while preserving upstream license records.
        names = {1: "SyncTV UI CJK", 2: "Regular", 3: "SyncTV UI CJK subset",
                 4: "SyncTV UI CJK", 6: "SyncTVUiCjk", 16: "SyncTV UI CJK"}
        for entry in font["name"].names:
            if entry.nameID in names:
                entry.string = names[entry.nameID].encode(entry.getEncoding())
        OUTPUT.parent.mkdir(parents=True, exist_ok=True)
        font.save(OUTPUT)
    print(f"Generated {OUTPUT.name}: {OUTPUT.stat().st_size} bytes.")


if __name__ == "__main__":
    main()
