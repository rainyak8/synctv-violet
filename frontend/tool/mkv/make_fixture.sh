#!/bin/sh
# Offline deterministic timing fixture. Use a fresh directory; never open an
# existing video. Requires FFmpeg with lavfi, libx264, E-AC-3, AAC and SubRip.
set -eu
[ "$#" = 1 ] && [ -n "$1" ] || { echo "Usage: $0 NEW_DIRECTORY" >&2; exit 2; }
case "$1" in
  /*) out=$1 ;;
  *) out=$PWD/$1 ;;
esac
umask 077
mkdir "$out"

subtitles() {
    cat <<EOF
1
00:00:00,000 --> 00:00:01,000
$1 0

2
00:00:08,008 --> 00:00:09,000
$1 8.008

3
00:05:00,000 --> 00:05:16,800
$1 300

4
00:09:56,596 --> 00:09:57,596
$1 596.596

5
00:10:00,000 --> 00:10:01,000
$1 600

6
00:10:10,000 --> 00:10:11,000
$1 610

EOF
}
subtitles 中文 > "$out/input-zh.srt"
subtitles English > "$out/input-en.srt"
subtitles External > "$out/extra.srt"

# Use Matroska's millisecond PTS for the reference pattern. Centre pixel
# (80,45) is white during [0,300) ms of each second, black otherwise.
# The 10 cells at x=8+16*i, y=82 encode the second in binary, MSB first.
video="testsrc2=size=160x90:rate=24000/1001:duration=612"
video="$video,drawbox=x=60:y=24:w=40:h=42:c=black:t=fill"
video="$video,drawbox=x=60:y=24:w=40:h=42:c=white:t=fill:enable='lt(mod(round(t*1000),1000),300)'"
video="$video,drawbox=x=0:y=76:w=160:h=14:c=black:t=fill"
i=0
while [ "$i" -lt 10 ]; do
    x=$((2 + 16 * i))
    divisor=$((1000 << (9 - i)))
    video="$video,drawbox=x=$x:y=78:w=12:h=10:c=white:t=fill:enable='mod(floor(round(t*1000)/$divisor),2)'"
    i=$((i + 1))
done

# Centre-only 880 Hz exercises real surround downmix. Trim the first 256
# samples to compensate E-AC-3 priming, keeping both first packets at PTS 0.
audio="aevalsrc=exprs='if(lt(mod(n,48000),14400),0.5*sin(2*PI*880*t),0)':s=48000:d=612,pan=5.1(side)|FC=c0"
ffmpeg -nostdin -v error -n -f lavfi -i "$video" -f lavfi -i "$audio" \
    -f srt -i "$out/input-zh.srt" -f srt -i "$out/input-en.srt" \
    -map 0:v:0 -map 1:a:0 -map 2:s:0 -map 3:s:0 \
    -c:v libx264 -pix_fmt yuv420p -preset veryfast -crf 20 \
    -g 96 -keyint_min 96 -sc_threshold 0 -bf 3 \
    -af 'atrim=start_sample=256,asetpts=PTS-STARTPTS+256' -c:a eac3 -b:a 384k \
    -c:s srt -metadata:s:s:0 language=zho -metadata:s:s:0 title=中文 \
    -metadata:s:s:1 language=eng -metadata:s:s:1 title=English \
    -disposition:s:0 default -disposition:s:1 0 -avoid_negative_ts disabled \
    "$out/source.mkv"
rm "$out/input-zh.srt" "$out/input-en.srt"

# Fail explicitly if the local muxer changed the reference seek boundary.
keyframes=$(ffprobe -v error -select_streams v:0 -show_packets \
    -show_entries packet=pts_time,flags -of csv=p=0 "$out/source.mkv")
printf '%s\n' "$keyframes" | awk -F, '$2 ~ /K/ && $1 <= 600 { last=$1 }
    END { if (last != 596.596) exit 1 }' || {
    echo "Unexpected keyframe before 600 s" >&2
    exit 1
}

# Independent progressive MP4 regression source, moving bars and 440 Hz.
ffmpeg -nostdin -v error -n \
    -f lavfi -i "testsrc=size=160x90:rate=25:duration=12" \
    -f lavfi -i "sine=frequency=440:sample_rate=48000:duration=12" \
    -map 0:v:0 -map 1:a:0 -c:v libx264 -pix_fmt yuv420p -preset veryfast \
    -g 50 -c:a aac -ac 2 -b:a 128k -movflags +faststart "$out/original.mp4"
