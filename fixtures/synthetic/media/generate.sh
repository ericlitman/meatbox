#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")"
marker=MBX-PRODUCER-7f3a
tone=(-f lavfi -i "sine=frequency=440:duration=0.5:sample_rate=8000")
quiet=(-hide_banner -loglevel error -y -bitexact)
work=$(mktemp -d)
trap 'rm -r "$work"' EXIT

ffmpeg "${quiet[@]}" "${tone[@]}" -ac 1 "$work/tone.wav"
lame --quiet -b 32 --tt "$marker" --ta "$marker" --add-id3v2 "$work/tone.wav" tone.mp3
printf 'ID3\004\000\020\000\000\000\034TIT2\000\000\000\022\000\000\003%s3DI\004\000\020\000\000\000\034' \
  "$marker" >>tone.mp3

ffmpeg "${quiet[@]}" "${tone[@]}" -ac 1 -c:a aac -b:a 24k -metadata artist="$marker" tone.m4a
ffmpeg "${quiet[@]}" "${tone[@]}" -ac 1 -c:a flac -metadata artist="$marker" tone.flac
ffmpeg "${quiet[@]}" "${tone[@]}" -ac 1 -c:a pcm_s16le -metadata artist="$marker" \
  -metadata comment="Lavf" tone.wav

ffmpeg "${quiet[@]}" -f lavfi -i "testsrc=size=64x64:rate=10:duration=0.5" "${tone[@]}" \
  -c:v libx264 -preset ultrafast -pix_fmt yuv420p -bsf:v filter_units=remove_types=6 \
  -c:a aac -b:a 24k -ac 1 -shortest \
  -metadata title="$marker" -metadata artist="$marker" \
  -metadata:s:v handler_name="$marker" -metadata:s:a handler_name="$marker" clip.mp4
printf '\000\000\000\101uuid\276\172\317\313\227\251\102\350\234\161\231\224\221\343\257\254<x:xmpmeta>%s</x:xmpmeta>' \
  "$marker" >>clip.mp4
