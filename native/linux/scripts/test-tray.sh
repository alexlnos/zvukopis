#!/bin/bash
# Run only inside an isolated Xvfb session and D-Bus. The daemon has no ALSA,
# USB, Bluetooth or physical capture modules, only an explicit virtual sink.
set -euo pipefail
test "${ZV_TEST_PRIVATE_DISPLAY:-}" = 1
test -n "${DISPLAY:-}" && test -n "${DBUS_SESSION_BUS_ADDRESS:-}"
app=$(realpath "$1")
here=$(cd "$(dirname "$0")" && pwd)
sandbox=$(mktemp -d)
cleanup() {
    if [[ -n ${tone:-} ]]; then kill "$tone" 2>/dev/null || true; wait "$tone" || true; fi
    if [[ -n ${server:-} ]]; then kill "$server" 2>/dev/null || true; wait "$server" || true; fi
    rm -rf -- "$sandbox"
}
trap cleanup EXIT
export HOME=$sandbox XDG_CONFIG_HOME=$sandbox/config XDG_RUNTIME_DIR=$sandbox XDG_CACHE_HOME=$sandbox/cache
export PULSE_SERVER=unix:$sandbox/audio GTK_A11Y=none ZVUKOPIS_NO_NETWORK=1 GSK_RENDERER=cairo
pulseaudio --exit-idle-time=-1 --daemonize=no --use-pid-file=no -n \
  -L "module-null-sink sink_name=zv_test" \
  -L "module-native-protocol-unix socket=$sandbox/audio" &
server=$!
for i in {1..80}; do
    if [[ -S $sandbox/audio ]] && pactl info >/dev/null 2>&1; then break; fi
    sleep .1
done
kill -0 "$server"
test "$(pactl get-default-source)" = zv_test.monitor
mkdir "$sandbox/stage"
cp "$here"/../{capture,capture_guard,recording_panel,recording_tray}.py "$sandbox/stage/"
cp "$here/../../en.json" "$sandbox/stage/"
cp "$app" "$sandbox/stage/zvukopis-linux"
cp "$(dirname "$app")/zvuk-worker" "$sandbox/stage/"
gst-launch-1.0 -q audiotestsrc volume=0.15 is-live=true '!' audioconvert '!' pulsesink device=zv_test &
tone=$!
python3 -I "$here/test-recording-ui.py" "$sandbox/stage"
python3 -I "$here/test-idle-tray.py" "$sandbox/stage/zvukopis-linux" "${@:2}"
