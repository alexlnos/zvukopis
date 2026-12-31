#!/bin/bash
# Test locally built packages on a disposable Ubuntu 24.04 x86-64 machine.
# Usage: test-clean-install.sh <package directory> [previous .deb or its directory]
# No desktop sockets, audio devices, host home, FUSE or build tree are mounted.
set -euo pipefail

if (( $# < 1 || $# > 2 )) || [[ ! -d $1 ]]; then
    echo "Usage: $0 PACKAGE_DIRECTORY [PREVIOUS_DEB_OR_DIRECTORY]" >&2
    exit 2
fi
shopt -s nullglob
deb=("$1"/Zvukopis-*-linux-deb-x64.deb)
image=("$1"/Zvukopis-*-linux-appimage-x64.AppImage)
if (( ${#deb[@]} != 1 || ${#image[@]} != 1 )); then
    echo "Expected one .deb and one AppImage in $1" >&2
    exit 2
fi
mounts=()
mount_package() {
    local source
    source=$(realpath -e "$1")
    [[ -f $source && $source != *,* ]] || { echo "Unsupported package path $1" >&2; exit 2; }
    mounts+=(--mount "type=bind,src=$source,dst=/qa/$2,readonly")
}
mount_package "${deb[0]}" current.deb
mount_package "${image[0]}" current.AppImage
if (( $# == 2 )); then
    previous=("$2")
    if [[ -d $2 ]]; then previous=("$2"/Zvukopis-*-linux-deb-x64.deb); fi
    (( ${#previous[@]} == 1 )) || { echo "Expected a single previous package" >&2; exit 2; }
    mount_package "${previous[0]}" previous.deb
fi

docker run --rm --init -i "${mounts[@]}" ubuntu:24.04 \
    bash -c 'cat > /tmp/check-install && exec bash /tmp/check-install' <<'CONTAINER'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8
source /etc/os-release
echo "$PRETTY_NAME"
[[ $VERSION_ID == 24.04 && $(dpkg --print-architecture) == amd64 ]]
sha256sum /qa/*
for package in /qa/*.deb; do
    [[ $(dpkg-deb -f "$package" Package) == zvukopis ]]
    [[ $(dpkg-deb -f "$package" Architecture) == amd64 ]]
done
version=$(dpkg-deb -f /qa/current.deb Version)

no_toolchain() {
    for tool in gcc g++ clang cc make cmake cargo rustc pkg-config; do
        if command -v "$tool"; then
            echo "Unexpected development tool $tool" >&2
            exit 1
        fi
    done
}

install_runtime() {
    local log=$1
    shift
    if ! apt-get -o Acquire::Retries=1 -o Acquire::http::Timeout=15 -o Dpkg::Use-Pty=0 \
        --no-install-recommends -y install "$@" >"$log" 2>&1; then
        tail -n 50 "$log" >&2
        exit 1
    fi
    grep -E 'Need to get|Fetched' "$log" || true
    no_toolchain
    apt-get check >/dev/null
    test -z "$(dpkg --audit)"
}

no_toolchain
apt-get -o Acquire::Retries=1 -o Acquire::http::Timeout=15 -o APT::Update::Error-Mode=any -qq update
install_runtime /tmp/display.log xvfb xauth xdotool openbox dbus-daemon \
    fonts-dejavu-core python3-minimal libgl1 libegl1
if dpkg-query -W libgtk-4-1 >/dev/null 2>&1 || command -v zvukopis; then
    echo 'Expected a clean machine without GTK4 or Zvukopis' >&2
    exit 1
fi

cat >/tmp/launch <<'LAUNCH'
#!/bin/bash
set -euo pipefail
cd "$HOME"
[ "$(id -u)" != 0 ]
stage=$1
expected=$2
export GDK_BACKEND=x11 GSK_RENDERER=cairo GTK_A11Y=none GSETTINGS_BACKEND=memory
export XDG_CONFIG_HOME="$HOME/config" XDG_CACHE_HOME="$HOME/cache" XDG_DATA_HOME="$HOME/data"
export XDG_RUNTIME_DIR="$HOME/run" PULSE_SERVER="unix:$HOME/no-sound"
export ZVUKOPIS_LIBRARY="$HOME/Library" ZVUKOPIS_NO_NETWORK=1 ZVUKOPIS_UPDATE_PROBE=1
mkdir -m700 -p "$XDG_RUNTIME_DIR" "$ZVUKOPIS_LIBRARY"
if [[ $stage == appimage ]]; then
    program=/qa/current.AppImage
    "$program" --appimage-extract > /dev/null
    worker=$HOME/squashfs-root/usr/bin/zvuk-worker
    export APPIMAGE_EXTRACT_AND_RUN=1
else
    program=/usr/bin/zvukopis
    worker=/usr/lib/zvukopis/zvuk-worker
fi
if compgen -G "/etc/xdg/autostart/*zvukopis*.desktop" >/dev/null ||
   compgen -G "$HOME/.config/autostart/*zvukopis*.desktop" >/dev/null; then
    echo "Unexpected login entry" >&2
    exit 1
fi
python3 - "$worker" "$stage" <<'WORKER'
import json, os, pathlib, subprocess, sys
worker, stage = sys.argv[1:]
root = pathlib.Path(os.environ["ZVUKOPIS_LIBRARY"])
env = dict(os.environ)
if stage == "appimage":
    env["LD_LIBRARY_PATH"] = str(pathlib.Path(worker).parents[1] / "lib")

def call(action, **values):
    raw = subprocess.check_output([worker], env=env, timeout=20,
                                  input=json.dumps(dict(action=action, **values)).encode())
    data = json.loads(raw)
    if not data.get("ok"):
        raise RuntimeError(data.get("error"))
    return data["value"]

# Exercise non-default values, including desktop options introduced after
# the previous QA snapshot. The legacy worker must read its original keys.
shared = dict(usage=False, diagnostics=False, updates=False, masked=False,
              english=True, follow=False, speakers=True, theme=2)
extra = dict(systemLanguage=False, grid=False, sidebar=False, sort=2,
             captions=True, notifications=True, speed=1.5)
if stage in ("deb", "appimage"):
    prefs = call("preferences")
    prefs.update(shared, **extra)
    call("configure", settings=prefs)
    project = {"name": "QA", "id": "cd642c30-03f2-40c3-9154-cd4483c70ea2", "color": 3}
    phrase = dict(id="fd642c30-03f2-40c3-9154-cd4483c70ea2", start=1.0, end=3.0,
                  speaker=0, text="Synthetic " + stage)
    record = dict(id="ed642c30-03f2-40c3-9154-cd4483c70ea2", title="QA " + stage,
                  created=794080851.25, source="file:///synthetic/fixture.wav",
                  projectID=project["id"], model="gigaam-v4-e2e-rnnt", language="ru",
                  diarize=False, wantsMinutes=False, status="Готово",
                  transcript=dict(names=["Test"], phrases=[phrase]))
    demo = dict(projects=[project], recordings=[record], initialized=True)
    (root / "Library.json").write_text(json.dumps(demo))

library = json.loads((root / "Library.json").read_bytes())
record = library["recordings"][0]
preview = call("preview", id=record["id"], provider="OpenAI API", model="gpt-5-mini", masked=True)
if record["transcript"]["phrases"][0]["text"] not in preview["messages"][0]:
    raise RuntimeError("worker could not read the saved transcript")
expected = shared if stage == "previous" else {**shared, **extra}
try:
    saved = call("preferences")
    if any(saved.get(key) != value for key, value in expected.items()):
        raise RuntimeError("changed preference values")
except RuntimeError as err:
    if stage != "previous":
        raise
    # Continue through GUI, reinstallation and purge, then fail the suite.
    print("FAIL previous worker on unchanged profile:", err, file=sys.stderr, flush=True)
    pathlib.Path("incompatible").touch()
else:
    print("OK", stage, "worker, synthetic library and preferences", flush=True)
WORKER
openbox > "$stage-wm.log" 2>&1 &
wm=$!
trap 'kill "$wm" 2>/dev/null || true; wait "$wm" 2>/dev/null || true' EXIT
sleep 0.7
"$program" > "$stage.out" 2> "$stage.err" &
pid=$!
failure() {
    tail -n 40 "$stage-wm.log" "$stage.out" "$stage.err"
    exit 1
}
win=
for n in {1..150}; do
    kill -0 "$pid" || failure
    win=$(xdotool search --onlyvisible --class '^zvukopis(-linux)?$' | head -n 1 || true)
    if [[ -n $win ]] && { [[ $stage == previous ]] || grep -Fqx "ZVUKOPIS_READY $expected" "$stage.out"; }; then
        break
    fi
    sleep 0.2
done
[[ -n $win ]] || failure
[[ $stage == previous ]] || grep -Fqx "ZVUKOPIS_READY $expected" "$stage.out" || failure
test -d "$ZVUKOPIS_LIBRARY/Models" || failure
timeout 10 xdotool windowactivate --sync "$win" || failure
sleep 1
xdotool key --clearmodifiers alt+F4 || failure
wait "$pid" || failure
if grep -Eq 'CRITICAL|panicked|error while loading shared libraries' "$stage.err"; then
    failure
fi
echo "OK $stage $expected visible window and normal exit"
LAUNCH

launch() {
    local home=$1 stage=$2 version=$3
    install -m700 -o ubuntu -g ubuntu -d "$home"
    if ! timeout 90 runuser -u ubuntu -- env -i HOME="$home" PATH=/usr/bin:/bin LC_ALL=C.UTF-8 \
        xvfb-run -a -s '-screen 0 1400x880x24 -nolisten tcp' dbus-run-session -- \
        bash /tmp/launch "$stage" "$version" >/tmp/launch.log 2>&1; then
        cat /tmp/launch.log >&2
        exit 1
    fi
    grep -E '^(OK|FAIL) ' /tmp/launch.log
}

# Run the portable build before the system package can supply missing dependencies.
launch /tmp/image-test appimage "$version"
install_runtime /tmp/deb.log /qa/current.deb

verify_installed() {
    local archive=$1 phase=$2 version
    version=$(dpkg-deb -f "$archive" Version)
    [[ $(dpkg-query -W -f='${Status}' zvukopis) == 'install ok installed' ]]
    [[ $(dpkg-query -W -f='${Version}' zvukopis) == "$version" ]]
    [[ $(readlink -f /usr/bin/zvukopis) == /usr/lib/zvukopis/zvukopis-linux ]]
    grep -Fxq 'Exec=zvukopis' /usr/share/applications/ru.zvukopis.linux.desktop
    test -s /usr/share/icons/hicolor/512x512/apps/ru.zvukopis.linux.png
    local extracted
    extracted=$(mktemp -d)
    dpkg-deb -x "$archive" "$extracted"
    for executable in zvukopis-linux zvuk-worker; do
        cmp "/usr/lib/zvukopis/$executable" "$extracted/usr/lib/zvukopis/$executable"
        sha256sum "/usr/lib/zvukopis/$executable"
    done
    echo "OK $phase installed files match $archive"
    launch /tmp/deb-profile "$phase" "$version"
}

verify_installed /qa/current.deb deb
sha256sum /tmp/deb-profile/Library/*.json > /tmp/profile.sha256
if [[ -f /qa/previous.deb ]]; then
    # QA often reuses the same semantic version. Reinstall the precise
    # archive and verify both binaries against its contents after dpkg.
    if cmp -s /qa/current.deb /qa/previous.deb; then
        echo 'Previous archive is identical to candidate' >&2
        exit 1
    fi
    dpkg -i /qa/previous.deb
    apt-get check >/dev/null
    sha256sum --check /tmp/profile.sha256
    verify_installed /qa/previous.deb previous
    sha256sum --check /tmp/profile.sha256
    echo 'OK previous binaries installed, profile hashes unchanged'

    dpkg -i /qa/current.deb
    apt-get check >/dev/null
    verify_installed /qa/current.deb restored
    sha256sum --check /tmp/profile.sha256
    echo 'OK returned to candidate'
fi
dpkg --purge zvukopis
for path in /usr/bin/zvukopis /usr/lib/zvukopis /usr/share/applications/ru.zvukopis.linux.desktop \
            /usr/share/icons/hicolor/512x512/apps/ru.zvukopis.linux.png; do
    [[ ! -e $path && ! -L $path ]]
done
test -z "$(dpkg --audit)"
if dpkg-query -W zvukopis >/dev/null 2>&1; then
    echo "Unexpected dpkg entry after purge" >&2
    exit 1
fi
sha256sum --check /tmp/profile.sha256
echo 'OK purge removed package files and preserved user data'
if [[ -f /tmp/deb-profile/incompatible ]]; then
    echo 'FAIL previous package cannot read preferences from the candidate' >&2
    exit 1
fi
echo 'PASS clean install'
CONTAINER
