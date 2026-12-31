#!/usr/bin/env python3
"""Exercise GTK file drops, drafts, source selection and per-record cancellation."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess as sp
import sys
import tempfile
import time

# A separate process is a real Xdnd source. GTK 3 is used only by the test helper.
SOURCE = """
import gi
gi.require_version("Gtk","3.0")
from gi.repository import Gtk, Gdk, GLib
import sys
from pathlib import Path
window=Gtk.Window(title="TestDrop")
window.set_decorated(False)
window.move(20,30)
window.set_default_size(120,90)
source=Gtk.EventBox()
source.add(Gtk.Label(label="Test files"))
source.drag_source_set(Gdk.ModifierType.BUTTON1_MASK,[Gtk.TargetEntry.new("text/uri-list",0,0)],Gdk.DragAction.COPY)
def data(widget,context,selection,info,time):
    selection.set_uris([Path(p).resolve().as_uri() for p in sys.argv[1:]])
source.connect("drag-data-get",data)
source.connect("drag-end",lambda *args:GLib.timeout_add(500, Gtk.main_quit))
window.add(source)
window.show_all()
Gtk.main()
"""

# Test process cancellation independently of recognition time. test-editor.py
# exercises the original worker against the local model files.
DELAY = """#!/usr/bin/python3
import json, os, sys, time
from pathlib import Path
req = json.load(sys.stdin)
assert req["action"] == "recognize"
root = Path(os.environ["ZVUKOPIS_LIBRARY"])
progress = root / "Progress" / (req["record"]["id"].upper() + ".json")
assert json.loads(progress.read_bytes())["fraction"] == 0
progress.write_text(json.dumps(dict(fraction=.42)))
(root / (req["record"]["title"] + ".pid")).write_text(str(os.getpid()))
time.sleep(80)
"""


def exercise(binary, home, shots):
    root = home / "library"
    (root / "Models").mkdir(parents=True)
    (root / "Models/gigaam-v4-e2e-rnnt-Q8_0.gguf").touch()
    (root / "Desktop.json").write_text(json.dumps(dict(
        speed=1.25, notifications=True, captions=True, usage=False, diagnostics=False, updates=False)))
    index = root / "Library.json"
    index.write_text(json.dumps(dict(recordings=[], initialized=True)))
    env = dict(os.environ, HOME=str(home), XDG_CONFIG_HOME=str(home / "config"),
               XDG_CACHE_HOME=str(home / "cache"), XDG_DATA_HOME=str(home / "share"),
               GTK_A11Y="none", GSETTINGS_BACKEND="memory", GSK_RENDERER="cairo",
               NO_AT_BRIDGE="1", PULSE_SERVER="unix:" + str(home / "no-sound"),
               ZVUKOPIS_NO_NETWORK="1", ZVUKOPIS_LIBRARY=str(root),
               ZVUKOPIS_RESOURCES=str(Path(__file__).resolve().parents[3] / "Resources"))
    exe = home / "zvukopis-linux"
    shutil.copy2(binary, exe)
    worker = home / "zvuk-worker"
    worker.write_text(DELAY)
    worker.chmod(0o700)
    files = [home / (name + ".wav") for name in ("alpha", "beta", "gamma", "new")]
    for file in files:
        sp.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi",
                "-i", "sine=f=500:r=16000:d=1", file], check=True, timeout=15, env=env)

    def records():
        return json.loads(index.read_bytes())["recordings"]

    def x(*args):
        return sp.check_output(["xdotool", *map(str, args)], timeout=12, text=True, env=env).strip()

    def click(px, py, button=1, delay=.7):
        x("mousemove", px, py, "click", button, "sleep", delay)

    def snap(name):
        if shots:
            sp.run(["import", "-window", "root", shots / (name + ".png")], env=env, check=True, timeout=8)

    def check(condition, step):
        deadline = time.monotonic() + 12
        while time.monotonic() < deadline:
            if condition():
                return
            time.sleep(.12)
        raise AssertionError((step, [(r["title"], r["status"]) for r in records()]))

    def drop():
        with sp.Popen([sys.executable, "-c", SOURCE, *files[:3]], env=env) as helper:
            try:
                window = x("search", "--sync", "--onlyvisible", "--name", "^TestDrop$").splitlines()[-1]
                x("windowmove", window, 20, 30, "sleep", .4,
                  "mousemove", 68, 64, "sleep", .2, "mousedown", 1, "sleep", .15,
                  "mousemove", 96, 85, "sleep", .25, "mousemove", 244, 155, "sleep", .2,
                  "mousemove", 612, 306, "sleep", .3, "mousemove", 779, 334, "sleep", .25,
                  "mouseup", 1, "sleep", 1, "mousemove", 117, 319, "sleep", .8)
                assert helper.wait(timeout=5) == 0
            finally:
                if helper.poll() is None:
                    helper.terminate()

    def run():
        proc = sp.Popen([exe], env=env, cwd=home)
        main = x("search", "--sync", "--onlyvisible", "--class", "zvukopis-linux").splitlines()[-1]
        x("windowactivate", "--sync", main, "sleep", 1.2)
        return proc

    def cancel(col):
        click(358 + col * 283, 218, 3, .45)
        click(499 + col * 283, 356)

    desk = sp.Popen(["openbox"], env=env, cwd=home)
    proc = None
    try:
        time.sleep(.8)
        proc = run()
        drop()
        snap("initial")
        click(798, 467, delay=.4)
        x("key", "Home", "Down", "Down", "Return", "sleep", .8)
        snap("whisper")
        x("key", "--delay", 180, "Tab", "Tab", "space", "sleep", .7)
        snap("languages")
        x("key", "--delay", 85, "Home", *(["Down"] * 9), "Return", "sleep", 1, "mousemove", 1225, 698)
        snap("import")
        click(705, 649)
        check(lambda: len(records()) == 3, "draft batch")
        first = records()
        assert all(r["language"] == "pl" and r["model"] == "whisper-small"
                   and r["status"] == "Черновик" for r in first)
        print("OK Xdnd drop and three Polish drafts without Whisper installed", flush=True)
        files[2].rename(home / "missing.wav")
        click(367, 218)
        # The portal is activated on demand. Wait for its window to take
        # focus before typing and for the original dialog before saving.
        original_window = x("getactivewindow")
        click(600, 349, delay=.2)
        check(lambda: x("getactivewindow") != original_window, "file chooser opened")
        x("sleep", .45)
        x("key", "ctrl+l", "sleep", .45, "key", "ctrl+a", "sleep", .2,
          "type", "--delay", 18, str(files[3]))
        x("sleep", .3, "key", "Return", "sleep", .25)
        check(lambda: x("getactivewindow") == original_window, "file chooser closed")
        x("sleep", .75)
        snap("replacement")
        click(697, 667)
        check(lambda: records()[2]["source"] == files[3].as_uri(), "replacement")
        assert records()[2]["id"] == first[2]["id"] and records()[:2] == first[:2]
        print("OK file chooser relinked only the missing source", flush=True)
        x("key", "alt+F4")
        assert proc.wait(timeout=8) == 0
        (home / "missing.wav").rename(files[2])
        index.write_text(json.dumps(dict(recordings=[], initialized=True)))
        proc = run()
        drop()
        click(827, 603)
        check(lambda: (root / "alpha.pid").exists(), "active process")
        def percent(record):
            return root / "Progress" / (record["id"].upper() + ".json")

        def current_job():
            return list((root / "Progress").glob("*.json"))

        alpha, beta, gamma = map(percent, records())
        active = Path("/proc") / (root / "alpha.pid").read_text()
        assert current_job() == [alpha] and json.loads(alpha.read_bytes())["fraction"] == .42
        cancel(1)
        check(lambda: records()[1]["status"] == "Отменено", "waiting job")
        assert active.exists() and not (root / "beta.pid").exists()
        assert current_job() == [alpha] and not beta.exists()
        cancel(2)
        check(lambda: (root / "gamma.pid").exists() and not active.exists(), "active job")
        assert [r["status"] for r in records()] == ["Отменено", "Отменено", "В очереди"]
        assert not (root / "beta.pid").exists()
        next_process = Path("/proc") / (root / "gamma.pid").read_text()
        assert current_job() == [gamma] and json.loads(gamma.read_bytes())["fraction"] == .42
        time.sleep(.55)
        snap("queue")
        cancel(0)
        check(lambda: all(r["status"] == "Отменено" for r in records())
              and not next_process.exists(), "last job")
        check(lambda: not current_job(), "clear progress")
        print("OK progress belongs only to the current record and is cleared on cancellation")
        print("OK waiting and active cancellation, worker exited and queue advanced", flush=True)
        x("key", "alt+F4")
        assert proc.wait(timeout=8) == 0
    except Exception:
        snap("failure")
        raise
    finally:
        if proc is not None and proc.poll() is None:
            x("key", "Escape", "sleep", .4, "key", "alt+F4")
            try:
                proc.wait(timeout=4)
            except sp.TimeoutExpired:
                proc.terminate()
                proc.wait(timeout=4)
        desk.terminate()
        desk.wait(timeout=4)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", type=Path)
    parser.add_argument("--shots", type=Path)
    args = parser.parse_args()
    if os.environ.get("ZV_TEST_PRIVATE_DISPLAY") != "1":
        parser.error("Use xvfb-run and dbus-run-session as described in README.md")
    if args.shots:
        args.shots.mkdir(parents=True)
    with tempfile.TemporaryDirectory(prefix="zvuk-imports-") as directory:
        exercise(args.binary.resolve(strict=True), Path(directory), args.shots)
