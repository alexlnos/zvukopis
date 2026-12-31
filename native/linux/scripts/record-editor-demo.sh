#!/usr/bin/env bash
# Record import -> local ASR -> editor -> undo/redo -> TXT export.
# Run on the Ubuntu host with an isolated demo directory containing:
# ISOLATED_DEMO, zvukopis-linux, resources/, library/Models and meeting-import.mp3.
set -euo pipefail

DIR=${1:-/tmp/zv-video-demo}
DIR=$(realpath -- "$DIR")
DISPLAY_NUMBER=${DISPLAY_NUMBER:-:95}
if [[ ! -f "$DIR/ISOLATED_DEMO" ]]; then
    printf 'Refusing to reset %s: create the ISOLATED_DEMO marker first.\n' "$DIR" >&2
    exit 1
fi
for required in zvukopis-linux meeting-import.mp3; do
    [[ -f "$DIR/$required" ]] || { printf 'Missing %s\n' "$DIR/$required" >&2; exit 1; }
done
[[ -d "$DIR/resources" ]] || { printf 'Missing %s\n' "$DIR/resources" >&2; exit 1; }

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
        [[ -z "$pid" ]] || kill "$pid" 2>/dev/null || true
    done
}
trap cleanup EXIT

export DISPLAY="$DISPLAY_NUMBER"
export LANG=C.UTF-8
export LIBGL_ALWAYS_SOFTWARE=1
Xvfb "$DISPLAY_NUMBER" -screen 0 1400x880x24 -nolisten tcp >"$DIR/xvfb-editor.log" 2>&1 &
XVFB_PID=$!
sleep 1
openbox >"$DIR/openbox-editor.log" 2>&1 &
OPENBOX_PID=$!
sleep 1

kill -0 "$XVFB_PID" "$OPENBOX_PID"
RUN=$(mktemp -d "$DIR/run-XXXXXXXX")
mkdir -p "$RUN/library" "$RUN/home"
ln -s "$DIR/library/Models" "$RUN/library/Models"
export HOME="$RUN/home" XDG_DATA_HOME="$RUN/home/data" XDG_CONFIG_HOME="$RUN/home/config" XDG_CACHE_HOME="$RUN/home/cache"
printf '%s' '{"projects":[],"recordings":[],"provider":"Codex CLI","initialized":true}' >"$RUN/library/Library.json"
EXPORT_PATH="$RUN/export.txt"
dbus-run-session -- env \
    ZVUKOPIS_LIBRARY="$RUN/library" \
    ZVUKOPIS_RESOURCES="$DIR/resources" \
    LIBGL_ALWAYS_SOFTWARE=1 \
    "$DIR/zvukopis-linux" >"$DIR/application-editor.log" 2>&1 &
APP_PID=$!
sleep 4

ffmpeg -hide_banner -loglevel warning -y \
    -f x11grab -draw_mouse 1 -framerate 30 -video_size 1400x880 \
    -i "$DISPLAY_NUMBER.0+0,0" -t 120 -c:v libx264 -preset veryfast -crf 22 \
    -pix_fmt yuv420p -movflags +faststart "$DIR/linux-editor-workflow.mp4" \
    >"$DIR/ffmpeg-editor.log" 2>&1 &
RECORD_PID=$!
sleep 2

click() {
    xdotool mousemove "$1" "$2" click 1
    sleep "${3:-2}"
}

click 1202 34 2
xdotool key ctrl+l
sleep 1
xdotool type --delay 20 "$DIR/meeting-import.mp3"
sleep 1
click 1200 850 1

ready=0
for _ in $(seq 1 30); do
    if python3 - "$RUN/library/Library.json" <<'PY'
import json
import sys
with open(sys.argv[1], encoding='utf-8') as source:
    document = json.load(source)
records = document['recordings']
raise SystemExit(0 if len(records) == 1
                 and records[0]['status'] == 'Готово'
                 and len(records[0]['transcript']['phrases']) == 11 else 1)
PY
    then
        ready=1
        break
    fi
    sleep 1
done
[[ "$ready" = 1 ]] || { printf 'Recognition did not finish.\n' >&2; exit 1; }

sleep 1
click 400 230 3
xdotool key ctrl+r
xdotool key ctrl+a
# Type Unicode via the private X11 clipboard: xdotool's temporary Cyrillic
# key mappings can drop letters or shift state under load.
python3 - <<'PY'
import gi
import subprocess
gi.require_version('Gtk', '4.0')
gi.require_version('Gdk', '4.0')
from gi.repository import Gdk, GLib, Gtk
Gtk.init()
loop = GLib.MainLoop()
clip = Gdk.Display.get_default().get_clipboard()
clip.set("Когда покажем макеты?")
def paste():
    subprocess.run(["xdotool", "key", "ctrl+v"], check=True)
    return False
GLib.timeout_add(200, paste)
GLib.timeout_add(1200, loop.quit)
loop.run()
PY
xdotool key ctrl+Return
sleep 2
check_edit() {
    python3 - "$RUN/library/Library.json" "$1" <<'PY'
import json, sys
with open(sys.argv[1], encoding='utf-8') as f:
    record = json.load(f)['recordings'][0]
assert record['status'] == 'Готово' and record['media']['copyDigest'] == record['media']['originalDigest']
assert record['transcript']['phrases'][0]['text'] == sys.argv[2]
PY
}
check_edit 'Когда покажем макеты?'
xdotool key ctrl+z
sleep 2
check_edit 'Когда мы сможем показать макеты?'
xdotool key ctrl+shift+z
sleep 2
check_edit 'Когда покажем макеты?'
xdotool key ctrl+z
sleep 2
check_edit 'Когда мы сможем показать макеты?'
xdotool key ctrl+e
sleep 3
click 700 52 0.5
xdotool key ctrl+a
xdotool type --delay 25 "$EXPORT_PATH"
sleep 1
click 1200 850 3
[[ -f "$EXPORT_PATH" ]] || { printf 'Export was not created.\n' >&2; exit 1; }
[[ $(wc -l <"$EXPORT_PATH") = 11 ]] || { printf 'Unexpected export length.\n' >&2; exit 1; }
[[ $(sha256sum < "$EXPORT_PATH" | cut -d' ' -f1) = 790de8d9136f292f50d3b821ac026336563892133542ef2825b7f7b2ee965493 ]]
xdotool key Escape
sleep 2
import -window root "$DIR/editor-final.png"

kill -INT "$RECORD_PID"
wait "$RECORD_PID" || true
RECORD_PID=
printf '%s\n' "$DIR/linux-editor-workflow.mp4"
