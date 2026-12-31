#!/usr/bin/env bash
# Record the currently implemented Linux workflow on an isolated Xvfb display.
# Run on the Ubuntu host. The caller supplies a synthetic demo directory with
# zvukopis-linux, resources/, library/ and meeting-import.mp3.
set -euo pipefail

DIR=${1:-/tmp/zv-screen-demo}
DISPLAY_NUMBER=${DISPLAY_NUMBER:-:99}
WIDTH=1400
HEIGHT=880
CAPTURES="$DIR/captures"
VIDEO="$DIR/linux-full-workflow.mp4"
mkdir -p "$CAPTURES"

XVFB_PID=
OPENBOX_PID=
APP_PID=
RECORD_PID=
cleanup() {
    if [[ -n "$RECORD_PID" ]] && kill -0 "$RECORD_PID" 2>/dev/null; then
        kill -INT "$RECORD_PID" 2>/dev/null || true
        wait "$RECORD_PID" 2>/dev/null || true
    fi
    for pid in "$APP_PID" "$OPENBOX_PID" "$XVFB_PID"; do
        if [[ -n "$pid" ]]; then
            kill "$pid" 2>/dev/null || true
        fi
    done
}
trap cleanup EXIT

export DISPLAY="$DISPLAY_NUMBER"
export LANG=C.UTF-8
export ZVUKOPIS_LIBRARY="$DIR/library"
export ZVUKOPIS_RESOURCES="$DIR/resources"
export LIBGL_ALWAYS_SOFTWARE=1

Xvfb "$DISPLAY_NUMBER" -screen 0 "${WIDTH}x${HEIGHT}x24" -nolisten tcp \
    >"$DIR/xvfb.log" 2>&1 &
XVFB_PID=$!
sleep 1
openbox >"$DIR/openbox.log" 2>&1 &
OPENBOX_PID=$!
sleep 1
"$DIR/zvukopis-linux" >"$DIR/application.log" 2>&1 &
APP_PID=$!
sleep 5

WINDOW=$(xdotool search --class zvukopis-linux | tail -n 1)
xdotool windowmove "$WINDOW" 0 0
xdotool windowfocus "$WINDOW"
sleep 1

ffmpeg -hide_banner -loglevel warning -y \
    -f x11grab -draw_mouse 1 -framerate 30 -video_size "${WIDTH}x${HEIGHT}" \
    -i "$DISPLAY_NUMBER.0+0,0" -t 120 -c:v libx264 -preset veryfast -crf 20 \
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

snapshot 01-library
click 100 180 2
snapshot 02-favorites
click 100 135 1.5
click 700 30 0.5
xdotool type --clearmodifiers --delay 90 'макеты'
sleep 2
snapshot 03-search-transcript
xdotool key --clearmodifiers ctrl+a
xdotool type --clearmodifiers --delay 90 'типографике'
sleep 2
snapshot 03b-search-title
xdotool key --clearmodifiers ctrl+a Delete
sleep 1.5
click 90 370 2
snapshot 04-project-studio
click 90 464 2
snapshot 05-project-lectures
click 100 135 1.5
# Remove and restore the favorite state, then verify the empty state.
click 495 176 1.5
click 100 180 2
snapshot 06-favorites-empty
click 100 135 1.5
click 495 176 1.5
snapshot 07-favorite-restored
# Sort by name and return to date ordering with direct menu clicks.
click 1230 106 0.8
xdotool key Down
sleep 2
snapshot 08-sort-name
click 1220 106 0.8
xdotool key Up
sleep 1.5
# Installed-model inventory (no downloads are started).
click 155 833 2
snapshot 09-models
xdotool key Escape
sleep 1.5
# Import the public synthetic audio fixture through the native file chooser.
click 1202 30 2
xdotool key --clearmodifiers ctrl+l
sleep 0.5
xdotool key --clearmodifiers ctrl+a
xdotool type --clearmodifiers --delay 20 "$DIR/"
sleep 0.5
xdotool key Return
sleep 2
snapshot 10a-import-folder
click 600 482 0.8
snapshot 10b-import-file-selected
click 1075 622 3
snapshot 10-imported
click 90 225 2
snapshot 11-queue
click 100 135 2
snapshot 12-final-library

kill -INT "$RECORD_PID"
wait "$RECORD_PID" || true
RECORD_PID=
printf '%s\n' "$VIDEO"
