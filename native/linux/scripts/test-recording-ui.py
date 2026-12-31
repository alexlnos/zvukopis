#!/usr/bin/env python3
"""Run with a private X server, D-Bus and a dedicated PulseAudio null sink."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
from unittest.mock import patch


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("directory", type=Path, help="folder containing the app and worker")
    args = parser.parse_args()
    base = args.directory.resolve()
    if not __debug__ or os.environ.get("ZV_TEST_PRIVATE_DISPLAY") != "1" or not os.environ.get("PULSE_SERVER", "").startswith("unix:"):
        parser.error("Test requires private display and virtual audio")
    if subprocess.check_output(["pactl","get-default-source"],text=True).strip() != "zv_test.monitor":
        parser.error("Test must never capture the user's microphone")
    # A monitor is never a microphone. Give the test tone its own virtual
    # input to exercise separate branches and reject physical devices.
    def sources():
        return {row.split("\t")[1] for row in subprocess.check_output(
            ["pactl", "list", "short", "sources"], text=True).splitlines()}
    if sources() != {"zv_test.monitor"}:
        parser.error("The test bus must contain only the virtual sink monitor")
    module = subprocess.check_output(["pactl", "load-module", "module-remap-source",
                                       "master=zv_test.monitor", "source_name=zv_mic"], text=True).strip()
    try:
        assert sources() == {"zv_test.monitor", "zv_mic"}
        run(base)
    finally:
        subprocess.run(["pactl", "unload-module", module], check=True)


def run(base):
    sys.dont_write_bytecode = True
    spec = importlib.util.spec_from_file_location("capture", base / "capture.py")
    capture = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(capture)
    capture.DBusGMainLoop(set_as_default=True)
    capture.Gst.init(None)
    import dbus
    import dbus.service

    class Watcher(dbus.service.Object):
        """Represent a tray on the test bus, including registration by path."""
        @dbus.service.method("org.kde.StatusNotifierWatcher", in_signature="s",
                             out_signature="", sender_keyword="sender")
        def RegisterStatusNotifierItem(self, path, sender=None):
            state["registered"] = (sender, str(path))

    if not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        parser.error("Use a private dbus-run-session")
    bus = dbus.SessionBus()
    name = dbus.service.BusName("org.kde.StatusNotifierWatcher", bus=bus, do_not_queue=True)
    watcher = Watcher(name, "/StatusNotifierWatcher")
    with tempfile.TemporaryDirectory(prefix="record-ui-") as tmp:
        worker = base / "zvuk-worker"
        os.environ.update(ZVUKOPIS_NO_NETWORK="1", ZVUKOPIS_WORKER=str(worker), ZVUKOPIS_LIBRARY=tmp)
        app = capture.Adw.Application(application_id="ru.zvukopis.capture.test", flags=capture.Gio.ApplicationFlags.NON_UNIQUE)
        state = {}

        def activate(a):
            state["project"] = "42054065-85bf-4769-8882-33126ec6065f"
            ui = capture.Capture(a, dict(project=None, projects=[{"id":state["project"], "name":"Synthetic"}],
                                         model="gigaam-v4-e2e-rnnt", language="ru",
                                         hasModel=False, voices=True))
            assert not ui.transcribe.get_sensitive() and not ui.transcribe.get_active()
            assert not ui.voices.get_sensitive()
            assert not ui.overlay.get_active()
            ui.overlay.set_active(True)
            assert ui.warning.get_visible()
            ui.overlay.set_active(False)
            ui.system.set_active(True)
            # No calls to a real desktop portal or any physical devices in this test.
            with patch.object(capture, "Portal") as portal:
                portal.return_value.open.side_effect = PermissionError()
                for kind in (0, 1):
                    ui.source.set_selected(kind)
                    ui.system.set_active(kind == 0)
                    ui.start(True)
                    portal.return_value.open.assert_called_with(kind+1)
                    assert ui.session is None and ui.pipe is None and ui.record.get_sensitive()
                    assert not (Path(tmp) / "Captures").exists()
                state["denied"] = portal.return_value.close.call_count == 2
            assert ui.access.get_visible()
            ui.project.set_selected(1)
            ui.source.set_selected(2)
            ui.system.set_active(True)
            assert ui.overlay.get_active() and not ui.warning.get_visible()
            ui.start(False)
            def check_preview():
                state["levels"] = [w.get_value() for w in ui.levels.values()]
                state["preview"] = not (Path(tmp) / "Captures").exists()
                ui.start(False)
                ui.mic.set_active(False)
                ui.start(True)
                assert ui.session and ui.session["project"] == state["project"]
                assert ui.muted and ui.microphone is None
                assert ui.panel.mic.get_visible() and not ui.pipe.get_by_name("mic_input")
                ui.panel.mic.emit("clicked")
                state["late"] = ui.microphone is not None and not ui.muted
                return False
            def inspect_tray():
                # Use a second client, not direct calls into the menu object.
                try:
                    owner, path = state["registered"]
                    connection = dbus.SessionBus(private=True)
                    item = connection.get_object(owner, path, introspect=False)
                    props = item.GetAll("org.kde.StatusNotifierItem",
                                        dbus_interface="org.freedesktop.DBus.Properties", signature="s")
                    menu = dbus.Interface(connection.get_object(owner, props["Menu"], introspect=False),
                                          "com.canonical.dbusmenu")
                    _, layout = menu.GetLayout(0, -1, [], signature="iias")
                    rows = {i: values["label"] for i, values, _ in layout[2]}
                    state["tray"] = rows[1] == "Продолжить" and rows[3] == "Показать панель"
                    for index in (3, 2, 1):
                        menu.Event(index, "clicked", 0, 0, signature="isvu")
                    connection.close()
                except Exception as error:
                    state["tray_error"] = str(error)

            def pause():
                assert ui.session and not ui.setup.get_visible()
                assert not ui.session["transcribe"] and not ui.session["diarize"]
                state["id"] = ui.session["id"]
                assert ui.panel.window.get_visible()
                ui.panel.mic.emit("clicked")
                ui.panel.pause.emit("clicked")
                state["paused"] = ui.paused and ui.muted
                state["clock"] = ui.panel.time.get_text()
                return False

            def hide():
                assert ui.panel.time.get_text() == state["clock"]
                ui.panel.hide.emit("clicked")
                assert not ui.panel.window.get_visible()
                assert (Path(tmp) / ".recording-panel-hidden").exists()
                threading.Thread(target=inspect_tray, daemon=True).start()
                return False

            def finish():
                if ui.session:
                    state["restored"] = (ui.panel.window.get_visible() and not ui.muted and
                                         not ui.paused and state["id"] == ui.session["id"] and
                                         not (Path(tmp) / ".recording-panel-hidden").exists())
                    ui.panel.stop.emit("clicked")
                    ui.finish(None)  # Ignore a duplicate stop.
                    state["clean"] = ui.panel is None and ui.tray is None
                else:
                    state["error"] = ui.state.get_text()
                    a.quit()
                return False
            for msec, action in [(1400,check_preview),(2600,pause),(3400,hide),(4700,finish),(16000,a.quit)]:
                capture.GLib.timeout_add(msec,action)
        app.connect("activate", activate)
        app.run([])
        assert "error" not in state and state["denied"] and state["preview"] and state["paused"],state
        assert all(state.get(k) for k in ("tray", "restored", "clean", "late")), state
        watcher.remove_from_connection()
        assert min(state["levels"]) > .01, state
        reply = json.loads(subprocess.check_output([worker], input=json.dumps({"action":"finish","id":state["id"]}).encode()))
        assert reply["ok"], reply.get("error")
        assert reply["value"]["status"] == "Готово", reply["value"]["status"]
        assert reply["value"]["projectID"].lower() == state["project"]
        info = reply["value"]["media"]
        assert not info["video"] and 1.5 < info["duration"] < 3.1, info["duration"]
        print("OK: project, portal refusal, preview, levels, late mic, panel pause/mute/hide, DBusMenu restore/unmute/resume, stop and save")


if __name__ == "__main__":
    main()
