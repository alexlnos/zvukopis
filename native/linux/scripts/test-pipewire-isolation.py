#!/usr/bin/env python3
"""Test per-application recording on a private PipeWire 1.0 / WirePlumber 0.4 graph.

Uses only synthetic tones, without a desktop session. Requires Python GI, GStreamer,
pactl, parec, a C compiler and Linux Landlock ABI 3+. Run from the source checkout.
"""
from array import array
from contextlib import ExitStack
import json
import math
import os
from pathlib import Path
import shutil
import signal
import subprocess as sp
import sys
import tempfile
import time
from unittest.mock import patch


# The sandbox is entered before importing GTK, GStreamer or starting any audio
# client. Refuse to run if device nodes and the desktop runtime are accessible.
SANDBOX = r"""
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/landlock.h>
#include <stdio.h>
#include <stdlib.h>
#include <sys/prctl.h>
#include <sys/syscall.h>
#include <unistd.h>

static void allow(int fd, const char *path, __u64 flags) {
    struct landlock_path_beneath_attr attr = {
        .allowed_access = flags, .parent_fd = open(path, O_PATH | O_CLOEXEC)
    };
    if (attr.parent_fd < 0 || syscall(SYS_landlock_add_rule, fd,
            LANDLOCK_RULE_PATH_BENEATH, &attr, 0) < 0) {
        perror(path);
        exit(1);
    }
    close(attr.parent_fd);
}

int main(int argc, char **argv) {
    if (syscall(SYS_landlock_create_ruleset, NULL, 0, LANDLOCK_CREATE_RULESET_VERSION) < 3) {
        fputs("Requires Linux Landlock ABI 3 or newer\n", stderr);
        return 1;
    }
    const __u64 read = LANDLOCK_ACCESS_FS_READ_FILE;
    const __u64 ro = read | LANDLOCK_ACCESS_FS_READ_DIR | LANDLOCK_ACCESS_FS_EXECUTE;
    struct landlock_ruleset_attr attr = {.handled_access_fs = (LANDLOCK_ACCESS_FS_TRUNCATE << 1) - 1};
    int fd = syscall(SYS_landlock_create_ruleset, &attr, sizeof(attr), 0);
    if (fd < 0) { perror("Landlock"); return 1; }
    allow(fd, "/usr", ro);
    allow(fd, "/etc", ro);
    allow(fd, "/proc", ro);
    allow(fd, ".", attr.handled_access_fs);
    allow(fd, "/dev/null", read | LANDLOCK_ACCESS_FS_WRITE_FILE);
    allow(fd, "/dev/zero", read | LANDLOCK_ACCESS_FS_WRITE_FILE);
    allow(fd, "/dev/urandom", read);
    allow(fd, "/dev/random", read);
    if (prctl(PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) || syscall(SYS_landlock_restrict_self, fd, 0)) {
        perror("Landlock restriction");
        return 1;
    }
    close(fd);
    const char *denied[] = {"/dev", "/sys", "/run", "/home", "/tmp", NULL};
    for (int i = 0; denied[i]; ++i)
        if (open(denied[i], O_RDONLY | O_DIRECTORY) >= 0 || errno != EACCES)
            return 1;
    if (argc > 1) execv(argv[1], argv + 1);
    perror("execv");
    return 1;
}
"""

SPA = """
context.spa-libs = {
  audio.convert.* = audioconvert/libspa-audioconvert
  support.* = support/libspa-support
}
"""
SERVER = SPA + """
context.properties = { core.daemon = true core.name = zv-private default.clock.rate = 48000 }
context.modules = [
  { name = libpipewire-module-protocol-native }
  { name = libpipewire-module-metadata }
  { name = libpipewire-module-spa-node-factory }
  { name = libpipewire-module-client-node }
  { name = libpipewire-module-access }
  { name = libpipewire-module-adapter }
  { name = libpipewire-module-link-factory }
  { name = libpipewire-module-session-manager }
]
context.objects = [
  { factory = spa-node-factory args = {
    factory.name = support.node.driver node.name = Dummy-Driver
    node.group = pipewire.dummy priority.driver = 20000
  } }
]
"""
PULSE = SPA + """
context.modules = [
  { name = libpipewire-module-protocol-native }
  { name = libpipewire-module-client-node }
  { name = libpipewire-module-adapter }
  { name = libpipewire-module-metadata }
  { name = libpipewire-module-protocol-pulse }
]
pulse.cmd = [
  { cmd = "load-module" args = "module-null-sink sink_name=zv_test rate=48000 channels=2" }
]
pulse.properties = { server.address = [ "unix:native" ] }
"""
# No discovery modules, device profiles, restore state or Bluetooth policy.
POLICY = """
load_module("metadata")
load_module("default-nodes")
load_module("si-node")
load_module("si-audio-adapter")
load_module("si-standard-link")
load_module("si-audio-endpoint")
load_module("default-nodes-api")
load_module("mixer-api")
local policy = { ["move"] = true, ["follow"] = true, ["audio.no-dsp"] = false }
load_script("create-item.lua", policy)
load_script("policy-node.lua", policy)
"""


def configuration(root):
    pw = root / "config/pipewire"
    wp = root / "config/wireplumber"
    for folder in [pw, wp / "private.lua.d", root / "run/pulse", root / "cache", root / "bin"]:
        folder.mkdir(parents=True)
    (pw / "server.conf").write_text(SERVER)
    (pw / "pulse.conf").write_text(PULSE)
    for name in ("client.conf", "client-rt.conf"):
        shutil.copyfile("/usr/share/pipewire/client.conf", pw / name)
    # Use WirePlumber's routing policy only. Its regular main.lua would discover hardware.
    base = Path("/usr/share/wireplumber")
    policy = (base / "policy.conf").read_text()
    assert "policy.lua" in policy, "WirePlumber 0.4 policy files required"
    (wp / "policy.conf").write_text(policy.replace("policy.lua", "private.lua"))
    shutil.copyfile(base / "policy.lua.d/00-functions.lua", wp / "private.lua.d/00-functions.lua")
    (wp / "private.lua.d/10-routing.lua").write_text(POLICY)
    (root / "pulse-client.conf").write_text("autospawn = no\n")
    for command in ("pactl", "parec"):
        shutil.copy2(shutil.which(command) or command, root / "bin" / command)
    return dict(PATH=f"{root}/bin:/usr/bin:/bin", HOME=str(root), TMPDIR=str(root),
                LANG="C.UTF-8", XDG_RUNTIME_DIR=f"{root}/run", XDG_CONFIG_HOME=f"{root}/config",
                XDG_CACHE_HOME=f"{root}/cache", XDG_DATA_HOME=f"{root}/data",
                PIPEWIRE_CONFIG_DIR=str(pw), WIREPLUMBER_CONFIG_DIR=str(wp),
                PIPEWIRE_REMOTE="zv-private", PIPEWIRE_RUNTIME_DIR=f"{root}/run",
                PULSE_SERVER=f"unix:{root}/run/pulse/native", PULSE_RUNTIME_PATH=f"{root}/run/pulse",
                PULSE_CLIENTCONFIG=f"{root}/pulse-client.conf", ZVUKOPIS_NO_NETWORK="1",
                DBUS_SESSION_BUS_ADDRESS=f"unix:path={root}/no-session-bus",
                DBUS_SYSTEM_BUS_ADDRESS=f"unix:path={root}/no-system-bus",
                GTK_A11Y="none", GIO_USE_VFS="local", GSETTINGS_BACKEND="memory")


def output(*args):
    return sp.check_output(args, timeout=4, text=True).strip()


def only_virtual_audio():
    assert os.environ["PULSE_SERVER"] == f"unix:{Path.cwd()}/run/pulse/native"
    assert "on PipeWire" in output("pactl", "info")
    for kind, name in [("sinks", "zv_test"), ("sources", "zv_test.monitor")]:
        items = output("pactl", "list", "short", kind).splitlines()
        assert len(items) == 1 and items[0].split()[1] == name, items
    assert output("pactl", "get-default-source") == "zv_test.monitor"
    graph = json.loads(output("pw-dump"))
    assert not any(item["type"] == "PipeWire:Interface:Device" for item in graph)


def stop(proc):
    if proc.poll() is None:
        proc.terminate()
    try:
        proc.wait(timeout=3)
    except sp.TimeoutExpired:
        proc.kill()
        proc.wait(timeout=3)


def start(stack, *cmd):
    # Stream removal produces expected diagnostics on the private Pulse server.
    log = stack.enter_context(open("servers.log", "a"))
    proc = sp.Popen(cmd, stderr=log)
    stack.callback(stop, proc)
    return proc


def wait_until(check, seconds=5):
    until = time.monotonic() + seconds
    while time.monotonic() < until:
        if check():
            return
        time.sleep(.05)
    raise TimeoutError(check)


def tones(data):
    # Left channel from stereo S16LE at 48 kHz, downsampled to 16 kHz.
    samples = array("h", data)[::6]

    def tone(freq):
        w = math.pi * freq / 8000
        basis = [complex(math.cos(i*w), math.sin(i*w)) for i in range(1600)]
        return max((abs(sum(x*y for x, y in zip(samples[i:i+1600], basis))) / 1600
                    for i in range(0, len(samples)-1599, 1600)), default=0)
    return tuple(round(tone(f), 1) for f in (500, 1200, 2300))

def exercise(capture, stale):
    context = capture.GLib.MainContext.default()
    gst = capture.Gst

    def pump(seconds):
        until = time.monotonic() + seconds
        while time.monotonic() < until:
            context.iteration(False)
            time.sleep(.002)

    with ExitStack() as stack:
        def launch(frequency):
            before = capture.streams()
            proc = start(stack, "gst-launch-1.0", "-q", "audiotestsrc", "volume=0.2",
                         "is-live=true", f"freq={frequency}", "!", "audioconvert", "!",
                         "pulsesink", "device=zv_test")
            wait_until(lambda: len(capture.streams()) == len(before) + 1)
            index, = set(capture.streams()) - set(before)
            return proc, index

        only_virtual_audio()
        wait_until(lambda: not capture.streams())
        launch(1200)
        selected, index = launch(500)
        only_virtual_audio()
        # Positive control. The private null sink must actually contain both tones.
        mix = sp.Popen(["parec", "--raw", "--format=s16le", "--channels=2", "--rate=48000",
                        "--device=zv_test.monitor"], stdout=sp.PIPE)
        try:
            control = tones(mix.stdout.read(192000))
            assert min(control[:2]) > 400, control
        finally:
            stop(mix)
            mix.stdout.close()

        original = capture.streams
        expected = original()[index]

        def snapshot():
            result = original()
            if stale:
                # Simulate a player closing after validation, before parec starts.
                stop(selected)
                wait_until(lambda: index not in original())
            return result

        data = bytearray()

        def receive(_pad, info):
            buf = info.get_buffer()
            data.extend(buf.extract_dup(0, buf.get_size()))
            return gst.PadProbeReturn.OK

        pipe = gst.parse_launch("appsrc name=isolated is-live=true format=time do-timestamp=true "
                                "caps=audio/x-raw,format=S16LE,rate=48000,channels=2,layout=interleaved "
                                "! fakesink sync=false")
        pipe.get_by_name("isolated").get_static_pad("src").add_probe(gst.PadProbeType.BUFFER, receive)
        stack.callback(pipe.set_state, gst.State.NULL)
        assert pipe.set_state(gst.State.PLAYING) != gst.StateChangeReturn.FAILURE
        with patch.object(capture, "streams", snapshot):
            stream = capture.WindowSound(pipe, index, expected, lambda: False)
        stack.callback(stream.close)
        if not stale:
            pump(1.8)
            before = tones(bytes(data))
            print("500/1200/2300 Hz, null sink and selected stream", control, before, flush=True)
            assert before[0] > 400 and max(before[1:]) < before[0] * .03, before
            stop(selected)
            wait_until(lambda: index not in capture.streams())
        pump(.5)
        at_loss = len(data)
        launch(2300)
        only_virtual_audio()
        pump(1.6)
        check = bytes(data) if stale else bytes(data[at_loss:])
        level = tones(check)
        label = "stale launch" if stale else "running player removed"
        print(label, "unexpected bytes", len(check), "levels", level, flush=True)
        assert not check, (label, len(check), level)
        if not stale:
            # Also check the final partial window and frames still buffered
            # while the player was being torn down, before the silence check.
            complete = tones(data + bytes((-len(data)) % (4800 * 4)))
            assert max(complete[1:]) < complete[0] * .03, ("brief fallback on exit", complete)
        assert not stream.watch and stream.process.poll() is not None, "orphaned recorder"
        msg = pipe.get_bus().timed_pop_filtered(gst.SECOND, gst.MessageType.ERROR | gst.MessageType.EOS)
        assert msg and msg.type == gst.MessageType.EOS, "missing EOS"
        print("OK", label, "ended without any fallback to the monitor or a new stream", flush=True)


def isolated():
    # A clean environment, dedicated sockets and the filesystem restrictions
    # are in place before loading the application or spawning the test graph.
    sys.path.insert(0, str(Path.cwd()))
    import capture
    capture.Gst.init(None)
    with ExitStack() as stack:
        start(stack, "pipewire", "-c", "server.conf")
        wait_until(Path("run/zv-private").is_socket)
        wp = start(stack, "wireplumber", "-c", "policy.conf")
        time.sleep(.5)
        start(stack, "pipewire-pulse", "-c", "pulse.conf")
        wait_until(Path("run/pulse/native").is_socket)
        wait_until(lambda: "zv_test.monitor" in output("pactl", "list", "short", "sources"))
        assert wp.poll() is None
        only_virtual_audio()
        nodes = [n["info"]["props"]["node.name"] for n in json.loads(output("pw-dump"))
                 if n["type"] == "PipeWire:Interface:Node"]
        assert sorted(nodes) == ["Dummy-Driver", "zv_test"], nodes
        print("Private graph", nodes, "with no hardware devices", flush=True)
        for stale in (False, True):
            exercise(capture, stale)


def main():
    if not __debug__ or sys.platform != "linux":
        raise SystemExit("Use Linux and Python with assertions enabled")
    with tempfile.TemporaryDirectory(prefix="zv-pw-qa-", dir="/tmp") as folder:
        root = Path(folder)
        env = configuration(root)
        source = Path(__file__).resolve().parents[1]
        for name in ("capture.py", "capture_guard.py", "recording_panel.py", "recording_tray.py"):
            shutil.copyfile(source / name, root / name)
        shutil.copyfile(__file__, root / "probe.py")
        sp.run(["cc", "-Wall", "-O2", "-o", "private", "-x", "c", "-"], input=SANDBOX,
               cwd=root, env=env, text=True, timeout=20, check=True)
        # Run only this private copy so the sandbox has no access to the checkout.
        run = ["./private", sys.executable, "-I", "-B", "-c",
               "import runpy;runpy.run_path('probe.py')['isolated']()"]
        proc = sp.Popen(run, cwd=root, env=env, start_new_session=True)
        try:
            result = proc.wait(timeout=55)
            if result:
                log = root / "servers.log"
                if log.exists():
                    print(log.read_text(errors="replace")[-3000:], file=sys.stderr)
                raise SystemExit(result)
        finally:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGKILL)
                proc.wait(timeout=5)


if __name__ == "__main__":
    main()
