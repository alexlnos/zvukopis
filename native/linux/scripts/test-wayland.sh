#!/usr/bin/env bash
# A private Wayland compositor and virtual audio, no access to the desktop bus.
set -euo pipefail
if [[ $# != 2 || ! $1 =~ ^(gnome|kwin)$ ]]; then
  echo "Usage: bash test-wayland.sh gnome|kwin /usr/lib/zvukopis" >&2
  exit 2
fi
script=$(realpath "$(dirname "$0")/test-recording-ui.py")
base=$(realpath "$2")
work=$(mktemp -d /tmp/zv-wayland.XXXXXXXX)
remove_workspace() {
  # The document portal can still be unmounting its FUSE directory when
  # dbus-run-session returns. Never descend into it or another filesystem.
  for n in {1..50}; do
    sleep .1
    if ! mountpoint -q "$work/doc" && rm -rf --one-file-system -- "$work" 2>/dev/null; then
      return 0
    fi
  done
  echo "Temporary Wayland session still busy at $work" >&2
  return 1
}
trap remove_workspace EXIT
unset DISPLAY WAYLAND_DISPLAY SESSION_MANAGER DBUS_SESSION_BUS_ADDRESS XDG_SESSION_ID
export HOME=$work XDG_RUNTIME_DIR=$work XDG_CACHE_HOME=$work/cache XDG_CONFIG_HOME=$work/config
export XDG_DATA_HOME=$work/data PULSE_SERVER=unix:$work/audio.sock
export WAYLAND_DISPLAY=wayland-zv XDG_SESSION_TYPE=wayland GSETTINGS_BACKEND=memory
export LIBGL_ALWAYS_SOFTWARE=1 GSK_RENDERER=cairo ZV_TEST_PRIVATE_DISPLAY=1 GTK_A11Y=none
dbus-run-session -- bash -seu -- "$1" "$base" "$script" <<'PRIVATE'
children=()
cleanup() {
  for pid in "${children[@]}"; do kill "$pid" 2>/dev/null || true; done
  wait || true
}
trap cleanup EXIT
await_socket() {
  for n in {1..150}; do [[ -S $1 ]] && return 0; sleep .1; done
  tail -20 "$2" >&2
  return 1
}
pulseaudio --exit-idle-time=-1 --daemonize=no --use-pid-file=no -n \
  -L 'module-null-sink sink_name=zv_test' \
  -L "module-native-protocol-unix socket=$HOME/audio.sock" >"$HOME/audio.log" 2>&1 &
children+=($!)
await_socket "$HOME/audio.sock" "$HOME/audio.log"
[[ $(pactl get-default-source) == zv_test.monitor ]]
gst-launch-1.0 -q audiotestsrc volume=0.15 is-live=true ! audioconvert ! pulsesink device=zv_test &
children+=($!)
case $1 in
  gnome)
    GNOME_SHELL_SESSION_MODE=gnome gnome-shell --wayland --headless --no-x11 --sm-disable \
      --virtual-monitor=1360x850 --wayland-display "$WAYLAND_DISPLAY" >"$HOME/desktop.log" 2>&1 &
    ;;
  kwin)
    QT_QPA_PLATFORM=offscreen KWIN_COMPOSE=Q kwin_wayland --virtual --no-lockscreen \
      --width 1360 --height 850 --socket "$WAYLAND_DISPLAY" >"$HOME/desktop.log" 2>&1 &
    ;;
esac
children+=($!)
await_socket "$XDG_RUNTIME_DIR/$WAYLAND_DISPLAY" "$HOME/desktop.log"
sleep 1
GDK_BACKEND=wayland python3 "$3" "$2"
PRIVATE
