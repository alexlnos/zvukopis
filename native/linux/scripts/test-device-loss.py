#!/usr/bin/env python3
"""Route private virtual microphones, then test recording loss and low space."""
import argparse
from contextlib import ExitStack
import importlib.util
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import tempfile
import time
from unittest.mock import Mock, patch


def test(base, home, failure):
    video_test = failure in ("video", "silent-start")
    keep_recording = failure == "mixed" or video_test
    socket = home / "test-audio.sock"
    os.environ.update(HOME=str(home), XDG_RUNTIME_DIR=str(home), XDG_CONFIG_HOME=str(home),
                      XDG_CACHE_HOME=str(home), PULSE_SERVER="unix:" + str(socket),
                      ZVUKOPIS_NO_NETWORK="1", ZVUKOPIS_WORKER=str(base / "zvuk-worker"),
                      ZVUKOPIS_LIBRARY=str(home / "library"), GTK_A11Y="none")
    server = sp.Popen(["pulseaudio", "--exit-idle-time=-1", "--daemonize=no",
                       "--use-pid-file=no", "-n", "-L", "module-null-sink sink_name=zv_test",
                       "-L", "module-native-protocol-unix socket=" + str(socket)])

    def ctl(*args):
        return sp.check_output(["pactl", *args], text=True, timeout=5).strip()

    tone = None
    try:
        for _ in range(50):
            if socket.is_socket():
                break
            time.sleep(.1)
        assert socket.is_socket() and server.poll() is None
        assert ctl("get-default-source") == "zv_test.monitor"
        assert len(ctl("list", "short", "sources").splitlines()) == 1
        sys.dont_write_bytecode = True
        spec = importlib.util.spec_from_file_location("capture", base / "capture.py")
        cap = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cap)
        cap.DBusGMainLoop(set_as_default=True)
        cap.Gst.init(None)
        app = cap.Adw.Application(application_id="ru.zvukopis.test.device",
                                  flags=cap.Gio.ApplicationFlags.NON_UNIQUE)
        state = {}

        def activate(application):
            nonlocal tone
            ui = cap.Capture(application, dict(project=None, model="gigaam-v4-e2e-rnnt",
                                               language="ru", hasModel=video_test,
                                               hasVoices=failure == "silent-start", voices=True))
            assert ui.transcribe.get_sensitive() == ui.transcribe.get_active() == video_test
            assert ui.voices.get_sensitive() == ui.voices.get_active() == (failure == "silent-start")
            ui.source.set_selected(2)
            # A system-output monitor must never silently become the microphone.
            ui.start(True)
            assert ui.session is None and "микрофон" in ui.state.get_text()
            with patch.object(cap, "space_margin", return_value=cap.STOP_BYTES):
                ui.start(True)
                assert ui.session is None and "места" in ui.state.get_text()
            assert not (home / "library" / "Captures").exists()
            primary = ctl("load-module", "module-null-source", "source_name=headset")
            fallback = ctl("load-module", "module-remap-source", "master=zv_test.monitor",
                           "source_name=builtin")
            ctl("set-default-source", "headset")
            tone = sp.Popen(["gst-launch-1.0", "-q", "audiotestsrc", "volume=0.2", "is-live=true",
                             "!", "audioconvert", "!", "pulsesink", "device=zv_test"])
            if failure == "mixed":
                ui.system.set_active(True)
            if video_test:
                # Substitute the source and the two portal properties only.
                # Keep the real mux, silence clock and detachable input.
                real_pipeline = cap.pipeline

                def synthetic(video, mic, system, recording, **kwargs):
                    assert video and not mic and not system and recording
                    pipe = real_pipeline(True, False, False, True, test=True)
                    find = pipe.get_by_name
                    pipe.get_by_name = lambda name: Mock() if name == "screen" else find(name)
                    return pipe

                ui.source.set_selected(0)
                ui.portal, ui.video = Mock(), (0, -1)
                faults.enter_context(patch.object(cap, "pipeline", synthetic))
                ui.mic.set_active(False)
                assert not ui.transcribe.get_sensitive() and not ui.transcribe.get_active()
                assert not ui.voices.get_sensitive() and not ui.voices.get_active()
                ui.system.set_active(True)
                assert ui.transcribe.get_sensitive() and ui.transcribe.get_active()
                assert ui.voices.get_sensitive() == ui.voices.get_active() == (failure == "silent-start")
                ui.transcribe.set_active(False)
                assert not ui.voices.get_sensitive() and not ui.voices.get_active()
                ui.transcribe.set_active(True)
                ui.system.set_active(False)
                if failure == "video":
                    ui.mic.set_active(True)
            ui.start(True)
            assert ui.session and ui.session["transcribe"] == (failure == "video")
            assert not ui.session["diarize"]
            if failure == "silent-start":
                assert ui.muted and ui.microphone is None
                assert not ui.pipe.get_by_name("mic_input")

                def late_microphone():
                    ui.toggle_mute(None)
                    assert not ui.muted and ui.microphone.active == "headset"
                    assert not ui.session["transcribe"] and not ui.session["diarize"]
                    state["late"] = True
                    return False

                cap.GLib.timeout_add(650, late_microphone)
            else:
                assert ui.microphone.active == "headset"
            state["id"] = ui.session["id"]
            state["ui"] = ui

            def unplug():
                ui.toggle_mute(None)
                assert ui.muted and ui.session["id"] == state["id"]
                ctl("unload-module", primary)
                return False

            def verify_switch():
                assert ui.session and ui.microphone.active == "builtin"
                assert ui.microphone.source.get_property("current-device") == "builtin"
                assert ui.notice.get_visible() and ui.muted and ui.microphone.volume.get_property("mute")
                # Even if a server moves the stream to a monitor, only the
                # verified virtual input may be unmuted.
                index = str(ui.microphone.source.get_property("source-output-index"))
                ctl("move-source-output", index, "zv_test.monitor")
                state["rerouted"] = True
                return False

            def resume():
                assert ui.microphone.source.get_property("current-device") == "builtin"
                assert ui.muted and ui.microphone.volume.get_property("mute")
                ui.toggle_mute(None)
                state["switched"] = True
                return False

            def disconnect():
                assert ui.session and ui.panel is not None
                assert ui.levels["mic_level"].get_value() > .01 and not ui.muted
                assert ui.session["id"] == state["id"]
                if failure == "server":
                    tone.terminate()
                    tone.wait(timeout=5)
                    server.terminate()
                elif failure == "last-input" or keep_recording:
                    ctl("unload-module", fallback)
                elif failure == "disk":
                    ui.check_space(cap.WARN_BYTES)
                    assert ui.notice.get_visible() and "Мало места" in ui.notice.get_text()
                    faults.enter_context(patch("capture_guard.space_margin", return_value=cap.STOP_BYTES))
                    ui.toggle_pause(None)
                    assert ui.paused
                else:
                    faults.enter_context(patch("capture_guard.os.fdatasync", side_effect=OSError()))
                    ui.checkpoint(force=True)
                state["lost"] = True
                return False

            cap.GLib.timeout_add(1500, unplug)
            cap.GLib.timeout_add(3000, verify_switch)
            cap.GLib.timeout_add(4450, resume)
            cap.GLib.timeout_add(6000, disconnect)
            if keep_recording:
                def replug():
                    assert ui.session and ui.session["id"] == state["id"] and not ui.busy
                    assert ui.microphone is None and not ui.mic.get_active() and ui.muted
                    assert ui.notice.get_visible() and "Микрофон недоступен" in ui.notice.get_text()
                    assert not ui.pipe.get_by_name("mic_input")
                    assert len(ui.pipe.get_by_name("mix").sinkpads) == 1
                    ctl("load-module", "module-remap-source", "master=zv_test.monitor",
                        "source_name=replacement")
                    ctl("set-default-source", "replacement")
                    return False

                def enable():
                    # A new default device must not re-enable the mic by itself.
                    assert ui.muted and ui.microphone is None
                    ui.toggle_mute(None)
                    assert not ui.muted and ui.microphone.active == "replacement"
                    return False

                def finish():
                    assert ui.session and ui.session["id"] == state["id"] and not ui.busy
                    assert ui.levels["mic_level"].get_value() > .01
                    state["continued"] = True
                    ui.finish(None)
                    return False

                cap.GLib.timeout_add(9000, replug)
                cap.GLib.timeout_add(9750, enable)
                cap.GLib.timeout_add(11000, finish)

        app.connect("activate", activate)
        cap.GLib.timeout_add(23000, app.quit)
        with ExitStack() as faults:
            app.run([])
        ui = state["ui"]
        assert all(state.get(key) for key in ("rerouted", "switched", "lost")), state
        assert ui.pipe is None and ui.session is None
        expected = 0 if keep_recording else {"disk": 20, "write": 21}.get(failure, 22)
        assert ui.exit_status == expected, ui.exit_status
        assert ui.panel is None and ui.tray is None
        uid = state["id"]

        def run(**request):
            result = json.loads(sp.check_output([base / "zvuk-worker"],
                                               input=json.dumps(request).encode(), timeout=80))
            assert result["ok"], result.get("error")
            return result["value"]

        assert run(action="pending") == [uid]
        recording = run(action="finish", id=uid)
        seconds = recording["media"]["duration"]
        assert recording["id"] == uid
        if keep_recording:
            assert state["continued"] and 10 < seconds < 13, seconds
            assert recording["media"]["video"] == video_test
            if failure == "silent-start":
                assert state["late"] and recording["status"] == "Готово" and not recording["diarize"]
            if video_test:
                video_path = home / "library/Media" / uid.upper() / "media.mp4"
                streams = json.loads(sp.check_output(["ffprobe", "-v", "error", "-show_streams",
                                                      "-of", "json", video_path]))["streams"]
                ends = {s["codec_type"]: float(s["start_time"]) + float(s["duration"]) for s in streams}
                assert abs(ends["video"] - ends["audio"]) < .25, ends
            wave = (home / "library/Media" / uid.upper() / "wave.bin").read_bytes()
            # During the outage the system tone survives, but video without
            # system audio has only its silent clock until explicitly enabled.
            assert (max(wave[425:475]) > 10) == (failure == "mixed")
            assert max(wave[510:530]) > 10
        else:
            assert 3 < seconds < 10, seconds
        assert run(action="pending") == [uid]
        (home / "library/Library.json").write_text(json.dumps({"recordings": [recording]}))
        assert run(action="ack", id=uid) and run(action="pending") == []
        print("OK live microphone switch, mute, resume,", failure, "and recovery, seconds", seconds)
    finally:
        if tone and tone.poll() is None:
            tone.terminate()
            tone.wait(timeout=10)
        if server.poll() is None:
            server.terminate()
        server.wait(timeout=15)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("directory", type=Path, help="directory with capture.py and zvuk-worker")
    parser.add_argument("--failure", choices=["server", "last-input", "disk", "write", "mixed", "video",
                                              "silent-start"],
                        default="server")
    args = parser.parse_args()
    if not __debug__ or os.environ.get("ZV_TEST_PRIVATE_DISPLAY") != "1" or not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        parser.error("Run under xvfb-run and dbus-run-session with ZV_TEST_PRIVATE_DISPLAY=1")
    with tempfile.TemporaryDirectory(prefix="zv-unplug-") as folder:
        test(args.directory.resolve(), Path(folder), args.failure)
