#!/usr/bin/env bash
# Record the implemented WinUI workflow through the existing VNC display :98.
# Start after run-demo.ps1 has opened the maximized app with the synthetic library.
set -euo pipefail

export DISPLAY=${DISPLAY_NUMBER:-:98}
export LANG=C.UTF-8
DIR=${1:-/tmp/zv-windows-demo}
CAPTURES="$DIR/captures"
VIDEO="$DIR/windows-full-workflow.mp4"
mkdir -p "$CAPTURES"
RECORD_PID=
cleanup() {
    if [[ -n "$RECORD_PID" ]] && kill -0 "$RECORD_PID" 2>/dev/null; then
        kill -INT "$RECORD_PID" 2>/dev/null || true
        wait "$RECORD_PID" 2>/dev/null || true
    fi
}
trap cleanup EXIT

ffmpeg -hide_banner -loglevel warning -y \
    -f x11grab -draw_mouse 1 -framerate 30 -video_size 1280x800 \
    -i "$DISPLAY.0+0,0" -t 120 -c:v libx264 -preset veryfast -crf 20 \
    -pix_fmt yuv420p -movflags +faststart "$VIDEO" \
    >"$DIR/ffmpeg.log" 2>&1 &
RECORD_PID=$!
sleep 2

click() {
    xdotool mousemove "$1" "$2"
    sleep 0.2
    xdotool click 1
    sleep "${3:-1.5}"
}
snapshot() {
    import -window root "$CAPTURES/$1.png"
}
set_clipboard() {
    xdotool key super+r
    sleep 0.5
    xdotool type --clearmodifiers --delay 20 "cmd /c type $1 | clip"
    xdotool key Return
    sleep 1
}

snapshot 01-library
click 80 173 2
snapshot 02-favorites
click 85 135 1.5
set_clipboard 'C:\dev\demo\search-layouts.txt'
click 620 65 0.5
xdotool key --clearmodifiers ctrl+v
sleep 2
snapshot 03-search-transcript
click 85 135 0.5
set_clipboard 'C:\dev\demo\search-typography.txt'
click 620 65 0.5
xdotool key --clearmodifiers ctrl+a
xdotool key --clearmodifiers ctrl+v
sleep 2
snapshot 03b-search-title
xdotool key --clearmodifiers ctrl+a Delete
sleep 1.5
click 90 326 2
snapshot 04-project-studio
click 85 405 2
snapshot 05-project-lectures
click 85 135 1.5
# Remove and restore the favorite state and verify the empty state.
click 490 208 1.5
click 80 173 2
snapshot 06-favorites-empty
click 85 135 1.5
click 490 208 1.5
snapshot 07-favorite-restored
# Sort by name and return to date ordering with direct menu clicks.
click 1100 149 0.8
click 1090 218 2
snapshot 08-sort-name
click 1100 149 0.8
click 1075 186 1.5
# Model inventory; no download is started.
click 60 750 2
snapshot 09-models
xdotool key Escape
sleep 1.5
# Import the public synthetic fixture. The picker remembers the Fixtures folder
# from the preflight import check, so select the actual row and click Import.
click 1130 80 2
snapshot 10a-file-dialog
click 230 203 0.8
snapshot 10b-file-selected
click 470 475 3
snapshot 10-imported
click 65 213 2
snapshot 11-queue
click 85 135 2
snapshot 12-final-library

kill -INT "$RECORD_PID"
wait "$RECORD_PID" || true
RECORD_PID=
printf '%s\n' "$VIDEO"
