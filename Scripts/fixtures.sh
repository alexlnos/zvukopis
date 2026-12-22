#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .build/fixtures
for ext in mp3 m4a wav aac flac ogg opus; do
  encoder=(-vn)
  case "$ext" in
    ogg|opus) encoder=(-c:a libopus) ;;
  esac
  ffmpeg -v error -y -i Fixtures/meeting.mp3 -t 3 "${encoder[@]}" ".build/fixtures/source.$ext"
done
for ext in mp4 mov mkv avi webm; do
  case "$ext" in
    webm) encoder=(-c:v libvpx-vp9 -deadline realtime -c:a libopus) ;;
    avi) encoder=(-c:v mpeg4 -c:a libmp3lame) ;;
    *) encoder=(-c:v libx264 -preset ultrafast -c:a aac) ;;
  esac
  ffmpeg -v error -y -loop 1 -i Fixtures/team.jpg -i Fixtures/meeting.mp3 -vf scale=640:360 \
    -pix_fmt yuv420p -t 3 "${encoder[@]}" ".build/fixtures/source.$ext"
done
ffmpeg -v error -y -i .build/fixtures/source.mp4 -map 0:v -map 0:a:0 -map 0:a:0 \
  -c:v copy -c:a pcm_s16le .build/fixtures/two.mkv
