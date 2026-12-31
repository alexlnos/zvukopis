#!/usr/bin/env python3
"""Only the selected virtual playback stream may reach a window recording."""
from array import array
import importlib.util
import math
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile
import time

sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("capture", Path(__file__).resolve().parents[1] / "capture.py")
capture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(capture)
gst = capture.Gst
gst.init(None)


def level(samples, hz):
    return abs(sum(v * complex(math.cos(i*hz*math.pi/8000), math.sin(i*hz*math.pi/8000))
                   for i, v in enumerate(samples))) / len(samples)


def run(folder):
    tones = []
    try:
        selected = None
        for frequency in (500, 1200):
            tones.append(sp.Popen(["gst-launch-1.0", "-q", "audiotestsrc", "volume=0.2",
                                   "is-live=true", f"freq={frequency}", "!", "audioconvert", "!",
                                   "pulsesink", "device=zv_test"]))
            for _ in range(80):
                items = capture.streams()
                if len(items) == len(tones):
                    break
                time.sleep(.05)
            assert len(items) == len(tones)
            if not selected:
                selected = next(iter(items.items()))
        path = folder / "window.mkv"
        pipe = capture.pipeline(True, False, True, True, test=True, isolated=True)
        assert not pipe.get_by_name("mic_input") and not pipe.get_by_name("system_input")
        pipe.get_by_name("file").set_property("location", str(path))
        sound = capture.WindowSound(pipe, *selected, lambda: False)
        try:
            assert pipe.set_state(gst.State.PLAYING) != gst.StateChangeReturn.FAILURE
            context = capture.GLib.MainContext.default()
            start = time.monotonic()
            while time.monotonic() - start < 5:
                context.iteration(False)
                time.sleep(.002)
            assert sound.watch
            # The unrelated stream keeps playing after the chosen one exits.
            tones[0].terminate()
            tones[0].wait(timeout=5)
            loss = time.monotonic()
            while time.monotonic() - loss < 1.8:
                context.iteration(False)
                time.sleep(.002)
            print("After loss, recorder process", sound.process.poll(), flush=True)
            pipe.send_event(gst.Event.new_eos())
            msg = pipe.get_bus().timed_pop_filtered(7*gst.SECOND, gst.MessageType.ERROR | gst.MessageType.EOS)
            assert msg and msg.type == gst.MessageType.EOS, msg.parse_error() if msg else "EOS"
        finally:
            pipe.set_state(gst.State.NULL)
            sound.close()
        samples = array("h", sp.check_output(["ffmpeg", "-v", "error", "-i", path, "-ac", "1",
                                               "-ar", "16000", "-f", "s16le", "-"]))
        levels = [(level(samples[i:i+3200], 500), level(samples[i:i+3200], 1200))
                  for i in range(16000, len(samples)-3200, 3200)]
        main, other = max(a for a,b in levels), max(b for a,b in levels)
        print(f"500 Hz selected {main:.1f}, 1200 Hz excluded {other:.1f}")
        assert main > 400 and other < main * .03
        time.sleep(.2)
        try:
            capture.WindowSound(pipe,*selected,lambda:False)
        except ValueError:
            print("OK removed source rejected, no monitor fallback")
        else:
            raise AssertionError("lost stream accepted")
    finally:
        for proc in tones:
            if proc.poll() is None:
                proc.terminate()
            proc.wait(timeout=5)


with tempfile.TemporaryDirectory(prefix="zv-privacy-") as temp:
    folder = Path(temp)
    socket = folder / "audio"
    os.environ.update(HOME=temp, XDG_RUNTIME_DIR=temp, XDG_CONFIG_HOME=temp, XDG_CACHE_HOME=temp,
                      PULSE_SERVER="unix:" + str(socket), ZVUKOPIS_NO_NETWORK="1")
    server = sp.Popen(["pulseaudio", "--exit-idle-time=-1", "--daemonize=no",
                       "--use-pid-file=no", "-n", "-L", "module-null-sink sink_name=zv_test",
                       "-L", "module-native-protocol-unix socket=" + str(socket)])
    try:
        for _ in range(60):
            if socket.is_socket():
                break
            time.sleep(.05)
        assert socket.is_socket() and server.poll() is None
        assert sp.check_output(["pactl", "get-default-source"], text=True).strip() == "zv_test.monitor"
        assert not capture.streams()
        run(folder)
    finally:
        server.terminate()
        server.wait(timeout=10)
