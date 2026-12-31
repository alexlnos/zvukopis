#!/usr/bin/env bash
# Show the localhost-only development VM on an isolated X11 display.
set -euo pipefail

DISPLAY_NUMBER=${DISPLAY_NUMBER:-:98}
export DISPLAY="$DISPLAY_NUMBER"
export LANG=C.UTF-8
XVFB_PID=
OPENBOX_PID=
cleanup() {
    [[ -z "$OPENBOX_PID" ]] || kill "$OPENBOX_PID" 2>/dev/null || true
    [[ -z "$XVFB_PID" ]] || kill "$XVFB_PID" 2>/dev/null || true
}
trap cleanup EXIT

Xvfb "$DISPLAY_NUMBER" -screen 0 1440x900x24 -nolisten tcp >/tmp/zv-windows-xvfb.log 2>&1 &
XVFB_PID=$!
sleep 1
openbox >/tmp/zv-windows-openbox.log 2>&1 &
OPENBOX_PID=$!
sleep 1
gvncviewer --zoom="${VNC_ZOOM:-100}" 127.0.0.1:90 &
VIEWER_PID=$!
sleep 3
WINDOW=$(xdotool search --class gvncviewer | tail -n 1)
xdotool windowmove "$WINDOW" 0 0
xdotool windowfocus "$WINDOW"
wait "$VIEWER_PID"
