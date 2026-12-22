#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
bash Scripts/package.sh debug
mkdir -p .build/captures
ffmpeg -v error -y -loop 1 -i Fixtures/team.jpg -i Fixtures/meeting.mp3 \
    -vf scale=800:450 -c:v libx264 -preset ultrafast -tune stillimage -pix_fmt yuv420p \
    -c:a aac -shortest .build/meeting.mp4
ZV_CAPTURE_PATH="$PWD/.build/captures" ZV_AUDIO_FIXTURE="$PWD/.build/meeting.mp4" \
    '.build/Звукопись Debug.app/Contents/MacOS/Zvukopis' --capture-fixtures
