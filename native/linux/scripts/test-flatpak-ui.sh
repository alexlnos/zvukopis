#!/usr/bin/env bash
# Run the installed app on a private X server with an ephemeral in-sandbox library.
set -euo pipefail
if [[ ${ZV_TEST_PRIVATE_DISPLAY:-} != 1 || -z ${DBUS_SESSION_BUS_ADDRESS:-} || -z ${DISPLAY:-} ]]; then
  echo "Use xvfb-run and dbus-run-session with ZV_TEST_PRIVATE_DISPLAY=1" >&2
  exit 2
fi
id=ru.zvukopis.linux
commit=$(flatpak info --show-commit "$id")
if [[ -n ${1:-} && $commit != "$1" ]]; then
  echo "Unexpected installed Flatpak commit $commit" >&2
  exit 1
fi
work=$(mktemp -d)
openbox >"$work/wm.log" 2>&1 &
wm=$!
cleanup() {
  if [[ -n ${app:-} ]]; then kill "$app" 2>/dev/null || true; fi
  kill "$wm" 2>/dev/null || true
  rm -rf -- "$work"
}
trap cleanup EXIT
sleep 1
flatpak run --unshare=network --env=ZVUKOPIS_NO_NETWORK=1 --env=GSK_RENDERER=cairo \
  --env=GSETTINGS_BACKEND=memory --env=GTK_A11Y=none --env=GDK_BACKEND=x11 \
  --env=ZVUKOPIS_LIBRARY=/tmp/test-library "$id" >"$work/app.log" 2>&1 &
app=$!
window=$(timeout 60 xdotool search --sync --onlyvisible --class '^zvukopis(-linux)?$' | tail -1) || {
  tail -30 "$work/app.log" >&2
  exit 1
}
xdotool windowactivate --sync "$window"
sleep 2
xdotool key --clearmodifiers alt+F4
status=0
wait "$app" || status=$?
app=
if [[ $status != 0 ]] || grep -Eiq 'undefined symbol|Failed to load icon|CRITICAL|panicked|error while loading' "$work/app.log"; then
  tail -30 "$work/app.log" >&2
  exit 1
fi
echo "OK Flatpak $commit, native window, icon loading and normal exit"
