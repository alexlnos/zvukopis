#!/usr/bin/env python3
"""Run in a dedicated 1400x880 Xvfb + D-Bus session, without network or audio devices."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import runpy
import shutil
import subprocess as sp
import tempfile
import time
import uuid


# Real preview code and consent UI, but the assistant subprocess is an offline
# test double next to a private copy of the app. A real provider is never run.
WORKER = """#!/usr/bin/python3
import json, os, sys, time
from pathlib import Path
root = Path(os.environ["ZVUKOPIS_LIBRARY"])
req = json.load(sys.stdin)
assert os.environ["ZVUKOPIS_NO_NETWORK"] == "1"
assert req["action"] == "send" and req["provider"] == "Codex CLI"
assert req.get("progress") is True
assert req["approved"]["messages"] and req["confirmations"] == len(req["approved"]["messages"])
assert not req.get("key")
mode = (root / "mode").read_text().strip()
(root / (mode + ".started")).write_text(str(os.getpid()))
if mode == "chat":
    assert req["question"] and not req["masked"]
    assert "Anna" in req["approved"]["messages"][0]
    answer = {"id":"535b3375-58d0-4316-aec7-e9865d3e4f2b", "question":req["question"],
              "answer":"Demo answer", "phraseIDs":[], "provider":"Codex CLI",
              "settings":{"model":"","effort":""}, "masked":False, "transcriptKey":"qa"}
    print(json.dumps({"ok":True, "value":{"chat":answer}}))
    sys.exit()
if mode == "wait":
    print(json.dumps({"progress": {"part": 1, "total": 1, "stage": "Fixture", "summary": "Public test summary"}}), flush=True)
    time.sleep(50)
else:
    time.sleep(1.5)
print(json.dumps({"ok": True, "value":{"minutes":{"summary":"Fixture only", "decisions":[], "tasks":[]}}}))
"""


READ_CLIPBOARD = """
import gi
gi.require_version("Gtk", "4.0")
from gi.repository import Gtk, Gdk, GLib
Gtk.init()
loop = GLib.MainLoop()
board = Gdk.Display.get_default().get_clipboard()
def done(clipboard, result):
    print(clipboard.read_text_finish(result))
    loop.quit()
board.read_text_async(None, done)
loop.run()
"""


def exercise(app, home, shots, details=False):
    root = home / "library"
    root.mkdir()
    config = home / "config"
    (config / "gtk-3.0").mkdir(parents=True)
    (config / "gtk-3.0/bookmarks").touch()
    env = dict(os.environ, HOME=str(home), XDG_CONFIG_HOME=str(config),
               XDG_CACHE_HOME=str(home / "cache"), XDG_DATA_HOME=str(home / "share"),
               ZVUKOPIS_RESOURCES=str(Path(__file__).resolve().parents[3] / "Resources"),
               GSETTINGS_BACKEND="memory", GSK_RENDERER="cairo", GTK_A11Y="none",
               PULSE_SERVER="unix:" + str(home / "no-sound"), ZVUKOPIS_NO_NETWORK="1",
               LANG="C.UTF-8", LC_ALL="C.UTF-8", ZVUKOPIS_LIBRARY=str(root))
    original = runpy.run_path(str(Path(__file__).with_name("test-timeline.py")))["fixture"](
        env, app.with_name("zvuk-worker"), root)
    index = root / "Library.json"

    def library():
        return json.loads(index.read_bytes())

    def record():
        return library()["recordings"][0]

    doc = library()
    alpha, beta = [dict(name=name, id=str(uuid.uuid4()), color=i + 1)
                   for i, name in enumerate(("Alpha", "Beta"))]
    doc["projects"] = [alpha, beta]
    doc["recordings"][0].update(projectID=alpha["id"], title="Weekly meeting")
    index.write_text(json.dumps(doc))
    src = root / "Media" / record()["id"].upper() / "media.mp4"
    digest = hashlib.sha256(src.read_bytes()).hexdigest()
    dest = home / "Revised.mp4"
    exe = home / "zvukopis-linux"
    shutil.copy2(app, exe)
    helper = home / "zvuk-worker"
    helper.write_text(WORKER)
    helper.chmod(0o700)
    (home / "secret-tool").symlink_to("/bin/false")
    env["PATH"] = str(home) + ":" + env["PATH"]

    def x(*cmd):
        return sp.check_output(["xdotool", *map(str, cmd)], timeout=10, text=True, env=env).strip()

    def click(px, py, delay=.48, button=1):
        x("mousemove", px, py, "click", button, "sleep", delay)

    def snap(name):
        if shots:
            sp.run(["import", "-window", "root", shots / (name + ".png")],
                   check=True, env=env, timeout=8)

    def check(condition, step, seconds=7):
        deadline = time.monotonic() + seconds
        while time.monotonic() < deadline:
            if condition():
                return
            time.sleep(.15)
        raise AssertionError(step)

    def menu(y):
        click(328, 218, .32, 3)
        click(500, y, .65)

    def assistant(mode):
        (root / "mode").write_text(mode)
        click(320, 207, 1.05)
        click(644, 160, .7)
        if mode == "wait":
            # Pick Codex once. The retry must restore this choice.
            click(885, 351, .4)
            x("key", "--delay", 100, "Down", "Down", "Return", "sleep", .45)
            snap("04-connection")
        click(825, 296, .9)
        prefs = json.loads((root / "Assistant.json").read_bytes())
        assert prefs["provider"] == "Codex CLI" and prefs["options"]["Codex CLI"]["model"] == ""
        snap("04-consent-" + mode)
        click(820, 646, .6)
        marker = root / (mode + ".started")
        check(marker.exists, "offline assistant did not start")
        if mode == "wait":
            click(644, 160, .8)
            snap("04-progress")
            x("key", "Escape", "sleep", .55)
        x("key", "Escape", "sleep", .55)
        return int(marker.read_text())

    def assistant_details():
        (root / "mode").write_text("chat")
        click(320, 207, 1.05)
        click(644, 160, .7)
        x("mousemove", 581, 478, "click", "--repeat", 3, "--delay", 130, 5, "sleep", .6)
        click(475, 572)
        x("key", "Escape", "sleep", .55)
        assert not json.loads((root / "Desktop.json").read_bytes())["masked"]

        click(726, 160, .55)
        click(703, 326)
        click(886, 499)
        x("key", "--delay", 100, "Down", "Down", "Return", "sleep", .5)
        click(827, 273, .7)
        snap("08-question")
        click(820, 647, .9)
        check(lambda: record().get("chat"), "sample question reply")
        assert record()["chat"][0]["question"] == "О чём договорились?"
        click(730, 160, .7)
        click(426, 605)
        snap("09-answer")
        text = sp.check_output(["/usr/bin/python3", "-I", "-c", READ_CLIPBOARD],
                               timeout=6, text=True, env=env)
        assert text == "Demo answer\n"
        x("key", "Escape", "sleep", .55)

        (root / "mode").write_text("wait")
        click(644, 160, .7)
        click(825, 296, .9)
        click(820, 647, .6)
        marker = root / "wait.started"
        check(marker.exists, "assistant did not start before exit")
        child = Path(f"/proc/{int(marker.read_text())}")
        x("key", "Escape", "sleep", .6, "key", "alt+F4", "sleep", .65)
        snap("10-exit")
        click(615, 518)
        assert proc.poll() is None and child.exists()
        x("key", "alt+F4", "sleep", .65)
        click(790, 517)
        assert proc.wait(timeout=10) == 0
        check(lambda: not child.exists(), "assistant still running after confirmed exit")
        assert not record().get("minutes") and record()["chat"][0]["answer"] == "Demo answer"
        print("OK persisted mask, sample question, copied answer, cancelled exit and confirmed stop", flush=True)

    desk = sp.Popen(["openbox"], env=env, cwd=home)
    proc = None
    try:
        time.sleep(.75)
        proc = sp.Popen([exe], cwd=home, env=env)
        main = x("search", "--sync", "--onlyvisible", "--class", "zvukopis-linux").splitlines()[-1]
        x("windowactivate", "--sync", main, "sleep", 1)
        if details:
            assistant_details()
            return
        snap("01-gallery")
        menu(360)
        time.sleep(.9)
        click(697, 450, .5)
        snap("02-preview")
        click(785, 595, 1.15)
        check(lambda: x("getactivewindow", "getwindowname") == "Weekly meeting", "detached editor")
        x("key", "ctrl+t", "sleep", .15, "key", "ctrl+a", "type", "--delay", 15, "Session")
        x("key", "Return", "sleep", .6)
        check(lambda: record()["title"] == "Session", "save from detached editor")
        snap("03-editor")
        click(846, 160)
        check(lambda: x("getactivewindow") == main, "reattach editor")
        x("key", "Escape", "sleep", .55)
        print("OK preview, detached editor, title commit, reattach", flush=True)

        pid = assistant("wait")
        assert Path(f"/proc/{pid}").exists()
        snap("04-running")
        menu(565)
        check(lambda: not Path(f"/proc/{pid}").exists(), "cancel active subprocess")
        assert not record().get("minutes")
        assistant("ready")
        check(lambda: (record().get("minutes") or {}).get("summary") == "Fixture only", "background reply")
        time.sleep(.45)
        snap("05-ready")
        print("OK stop from card, retry, save while editor closed (offline response)", flush=True)

        click(204, 418, .35)
        click(186, 471, .6)
        x("key", "ctrl+a", "type", "--delay", 12, "Gamma")
        click(752, 467, .2)
        click(795, 528)
        check(lambda: library()["projects"][1]["name"] == "Gamma", "project rename")
        assert library()["projects"][1]["color"] == 5
        menu(485)
        x("key", "ctrl+a", "type", "--delay", 12, "Revised")
        click(788, 466, .34)
        click(670, 590, .38)
        click(777, 530)
        check(lambda: record().get("projectID") == beta["id"] and record()["title"] == "Revised", "move")
        assert record()["transcript"]["phrases"] == original
        assert record()["minutes"]["summary"] == "Fixture only"
        snap("06-moved")
        menu(526)
        check(lambda: x("getactivewindow") != main, "save dialog")
        x("sleep", .65, "key", "ctrl+a", "type", "--delay", 12, dest)
        x("sleep", .45, "key", "Return", "sleep", .85)
        check(dest.exists, "MP4 export")
        assert hashlib.sha256(dest.read_bytes()).hexdigest() == digest
        click(204, 420, .32)
        click(208, 510)
        click(790, 523, .65)
        check(lambda: len(library()["projects"]) == 1 and not record().get("projectID"), "remove project")
        assert src.is_file()
        menu(566)
        snap("07-confirm")
        click(790, 545)
        check(lambda: not library()["recordings"] and not src.parent.exists(), "remove recording")
        assert hashlib.sha256(dest.read_bytes()).hexdigest() == digest
        x("key", "alt+F4")
        assert proc.wait(timeout=10) == 0
        print("OK project edit, color, move, MP4 digest, remove project and recording, export intact")
    except BaseException:
        snap("failed")
        raise
    finally:
        for p in (proc, desk):
            if p and p.poll() is None:
                p.terminate()
                p.wait(timeout=10)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("executable", type=Path)
    parser.add_argument("--shots", type=Path)
    parser.add_argument("--assistant-details", action="store_true",
                        help="Also check the private clipboard, saved masking and exit with a pending reply")
    args = parser.parse_args()
    if not __debug__ or os.environ.get("ZV_TEST_PRIVATE_DISPLAY") != "1" or not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        parser.error("Use private Xvfb and dbus-run-session with ZV_TEST_PRIVATE_DISPLAY=1")
    if args.shots:
        args.shots.mkdir(mode=0o700)
    with tempfile.TemporaryDirectory(prefix="zv-actions-") as directory:
        exercise(args.executable.resolve(strict=True), Path(directory).resolve(), args.shots)
    if args.assistant_details:
        with tempfile.TemporaryDirectory(prefix="zv-assistant-ui-") as directory:
            exercise(args.executable.resolve(strict=True), Path(directory).resolve(), args.shots, details=True)
