#!/usr/bin/env bash
# Run a trusted AppImage on an isolated display with one logical CPU and no swap.
# Usage: test-appimage-memory.sh PACKAGE.AppImage MODELS [MiB ...]
# Only the package, this project's test/fixture and two specific model files are
# mounted read-only. The networked dependency download never sees these files.
set -euo pipefail
if (( $# < 2 )); then
    echo 'Expected PACKAGE.AppImage MODELS [MiB ...]' >&2
    exit 2
fi
base=$(cd "$(dirname "$0")" && pwd)
image=$(realpath -e "$1")
models=$(realpath -e "$2")
shift 2
(( $# )) || set -- 2048 1024 768
for mib in "$@"; do
    [[ $mib =~ ^[0-9]{3,4}$ && $mib -ge 512 && $mib -le 4096 ]] || exit 2
done
[[ -x $image && $image == *.AppImage && $(docker info --format '{{.CgroupVersion}}') == 2 ]]
fixture=$(realpath -e "$base/../../../Fixtures/meeting.mp3")
check="$base/test-offline-import.py"
mounts=()
mount_input() {
    local source
    source=$(realpath -e "$1")
    [[ -f $source && $source != *,* ]]
    mounts+=(--mount "type=bind,src=$source,dst=/qa/$2,readonly")
}
mount_input "$image" current.AppImage
mount_input "$fixture" Fixtures/meeting.mp3
mount_input "$check" native/linux/scripts/test-offline-import.py
for entry in gigaam-v4-e2e-rnnt-Q8_0.gguf silero-vad-v6.2-F32.gguf; do
    mount_input "$models/$entry" "Models/$entry"
done
sha256sum "$image" "$fixture"
cache=$(mktemp -d)
trap 'rm -rf -- "$cache"' EXIT
docker run --rm --cpus=1 --memory=1024m --memory-swap=1024m ubuntu:24.04 bash -ec '
    export DEBIAN_FRONTEND=noninteractive
    apt-get -o Acquire::Retries=1 -o Acquire::http::Timeout=18 -o APT::Update::Error-Mode=any -qq update >&2
    apt-get --download-only --no-install-recommends -y install xvfb xauth xdotool openbox dbus-daemon fonts-dejavu-core python3-minimal libgl1 libegl1 time >&2
    cd /var/cache/apt/archives; tar -cf - ./*.deb' 2>"$cache/apt.log" |tar -C "$cache" -xf - ||
    { tail -20 "$cache/apt.log" >&2; exit 1; }

for mib in "$@"; do
    echo "Testing $mib MiB"
    docker run --rm --init --cpus=1 --memory="$mib"m --memory-swap="$mib"m \
        --network=none --pids-limit=512 --mount "type=bind,src=$cache,dst=/debs,readonly" \
        "${mounts[@]}" -e LIMIT="$mib" -i ubuntu:24.04 bash -es <<'CONTAINER'
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive LC_ALL=C.UTF-8
test ! -e /dev/snd
test "$(cat /sys/fs/cgroup/memory.max)" = "$((LIMIT * 1048576))"
test "$(cat /sys/fs/cgroup/memory.swap.max)" = 0
test "$(cat /sys/fs/cgroup/cpu.max)" = '100000 100000'
apt-get -o Dpkg::Use-Pty=0 --no-install-recommends -y install /debs/*.deb >/tmp/display.log 2>&1 ||
    { tail -15 /tmp/display.log >&2; exit 1; }
if command -v ffmpeg || command -v ffprobe || command -v gcc || command -v cargo; then
    echo "Expected a clean Ubuntu image" >&2
    exit 1
fi
# Accommodate model files that are private to another UID on the host.
mkdir /tmp/models
for path in /qa/Models/*.gguf; do
    if runuser -u ubuntu -- test -r "$path"; then
        ln -s "$path" /tmp/models/
    else
        install -m 400 -o ubuntu "$path" /tmp/models/
    fi
done
export OMP_NUM_THREADS=1 OPENBLAS_NUM_THREADS=1 ZV_TEST_PRIVATE_DISPLAY=1
export ZVUKOPIS_NO_NETWORK=1 GDK_BACKEND=x11 PULSE_SERVER=unix:/tmp/no-audio
runuser -u ubuntu -- python3 - <<'MEASURE'
from pathlib import Path
import os
import subprocess
import time

root = Path("/sys/fs/cgroup")
def read(table):
    return {k: int(v) for k, v in (row.split() for row in (root / table).read_text().splitlines())}

cpu = min(os.sched_getaffinity(0))
os.sched_setaffinity(0, {cpu})
assert len(os.sched_getaffinity(0)) == 1 and os.geteuid() != 0
before = read("memory.events")
start = time.monotonic()
peak_anon = peak_total = 0
cmd = ["timeout", "290", "/usr/bin/time", "-f", "largest_process_rss_kib=%M",
       "xvfb-run", "-a", "-s", "-screen 0 1360x850x24 -nolisten tcp",
       "dbus-run-session", "--", "python3", "/qa/native/linux/scripts/test-offline-import.py",
       "/qa/current.AppImage", "/tmp/models"]
with subprocess.Popen(cmd) as process:
    while process.poll() is None:
        peak_anon = max(peak_anon, read("memory.stat")["anon"])
        peak_total = max(peak_total, int((root / "memory.current").read_text()))
        time.sleep(0.05)

events = read("memory.events")
oom = events["oom_kill"] - before["oom_kill"]
print(f"limit_mib={os.environ['LIMIT']} one_cpu={cpu} wall_seconds={time.monotonic()-start:.2f} "
      f"sampled_anon_mib={peak_anon/1048576:.1f} sampled_total_mib={peak_total/1048576:.1f} "
      f"oom_kill={oom} exit={process.returncode}")
assert process.returncode == 0 and not oom
MEASURE
CONTAINER
done
