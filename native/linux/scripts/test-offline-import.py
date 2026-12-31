#!/usr/bin/env python3
"""Check the real packaged GTK queue, decoder and ASR in an empty private home."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess as sp
import tempfile
import time
import uuid


def desktop_labels():
    """Inspect our application through AT-SPI on the disposable display."""
    import pyatspi
    from gi.repository import GLib

    # AT-SPI caches the children of open dialogs. Pump removal notifications
    # before looking for the preview exposed by closing the upper dialog.
    context = GLib.MainContext.default()
    while context.pending():
        context.iteration(False)

    names = []

    def visit(node):
        if node is None or len(names) > 500:
            return
        name = node.name
        if name:
            names.append(name)
        for i in range(node.childCount):
            visit(node.getChildAtIndex(i))

    try:
        visit(pyatspi.Registry.getDesktop(0))
    except Exception:
        # A transient child can disappear while the app replaces a dialog.
        return []
    return names


def wait_labels(predicate, message):
    deadline = time.monotonic() + 9
    while time.monotonic() < deadline:
        names = desktop_labels()
        if predicate(names):
            return
        time.sleep(.25)
    raise AssertionError(f"{message}. Accessible controls: {names[:80]}")


def x(*args):
    return sp.check_output(["xdotool", *args], text=True, timeout=10).strip()


def photograph(shots, win, tag):
    time.sleep(.55)
    if shots:
        shots.mkdir(exist_ok=True, parents=True)
        sp.run(["import", "-window", win, shots / f"{tag}.png"], check=True, timeout=10)


def enter_queue(case, win, index, shots, env):
    assert x("getdisplaygeometry") == "1400 880", "Use an Xvfb screen of 1400x880."
    x("windowactivate", "--sync", win)
    wait_labels(lambda names: "Очередь" in names and "Test" in names, "Library did not open")
    # The first click while the compositor finishes showing the window can
    # activate it without selecting the sidebar item. Wait for its heading.
    for _ in range(3):
        x("mousemove", "110", "224", "click", "1", "mousemove", "397", "77", "sleep", ".5")
        names = desktop_labels()
        if names.count("Очередь") >= 2 and "Очередь 1" in names:
            break
    else:
        raise AssertionError("Queue did not open before the final item finished")
    photograph(shots, win, f"queue-{case}")
    other = None
    if case == "minimized":
        x("windowminimize", "--sync", win)
    elif case == "inactive":
        other = sp.Popen(["xmessage", "-title", "Other QA window", "Focus check"], env=env,
                         stdout=sp.DEVNULL, stderr=sp.DEVNULL)
    try:
        if other is not None:
            second = x("search", "--sync", "--onlyvisible", "--name", "^Other QA window$").splitlines()[-1]
            x("windowactivate", "--sync", second)
            assert x("getactivewindow") == second
        assert json.loads(index.read_bytes())["recordings"][0]["status"] == "В очереди", "Queue finished too soon"
        return other
    except Exception:
        if other is not None and other.poll() is None:
            other.terminate()
            other.wait(8)
        raise


def verify_queue(case, win, shots):
    time.sleep(1.3)
    if case == "active":
        assert x("getactivewindow") == win
        wait_labels(lambda names: "Оригинал и копия" in names, "Missing original/copy dialog")
        photograph(shots, win, "queue-ready")
        x("mousemove", "700", "607", "click", "1", "mousemove", "396", "74")
        time.sleep(.8)
        photograph(shots, win, "queue-preview")
        wait_labels(lambda names: "Оригинал и копия" not in names and "Открыть редактор" in names,
                    "Missing preview after closing original/copy dialog")
        x("mousemove", "1025", "272", "click", "1", "mousemove", "396", "74")
        wait_labels(lambda names: "Все записи" in names and "Открыть редактор" not in names,
                    "Preview did not close")
    else:
        if case == "minimized":
            output = sp.check_output(["xprop", "-id", win, "WM_STATE"], text=True, timeout=10)
            assert "Iconic" in output, output
        else:
            assert x("getactivewindow", "getwindowname") == "Other QA window", "Focus was stolen"
        x("windowactivate", "--sync", win)
        time.sleep(.8)
        wait_labels(lambda names: "Очередь пуста" in names and "Оригинал и копия" not in names
                    and "Открыть редактор" not in names, "Queue changed while inactive")
        photograph(shots, win, f"queue-{case}-returned")
    print(f"OK queue result {case}", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("app", type=Path)
    parser.add_argument("models", type=Path)
    parser.add_argument("--queue-result", choices=["active", "inactive", "minimized"],
                        help="Also check queue completion on 1400x880 Xvfb (pyatspi, xmessage, xprop)")
    parser.add_argument("--shots", type=Path, help="Save queue screenshots via ImageMagick")
    args = parser.parse_args()
    if not __debug__:
        parser.error("Run with assertions enabled")
    if args.shots and not args.queue_result:
        parser.error("--shots requires --queue-result")
    if os.environ.get("ZV_TEST_PRIVATE_DISPLAY") != "1" or not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        parser.error("Use a private Xvfb and D-Bus session")
    repo = Path(__file__).resolve().parents[3]
    source = repo / "Fixtures/meeting.mp3"
    assert hashlib.sha256(source.read_bytes()).hexdigest() == "07ae220532fd125861bfade2c493647bfb8ef76f9434389f42afd042ae431c5c"
    with tempfile.TemporaryDirectory(prefix="zv-offline-") as tmp:
        home = Path(tmp)
        root = home / "Library"
        models = root / "Models"
        models.mkdir(parents=True)
        for name in ("gigaam-v4-e2e-rnnt-Q8_0.gguf","silero-vad-v6.2-F32.gguf"):
            shutil.copyfile(args.models / name, models / name)
        sample = home / "пример #1.mp3"
        shutil.copyfile(source,sample)
        uid = uuid.uuid4()
        record = {"id":str(uid),"source":sample.as_uri(),"title":"Test","status":"В очереди","created":1.,
                  "model":"gigaam-v4-e2e-rnnt","language":"ru","diarize":False,"wantsMinutes":False,
                  "transcript":{"phrases":[],"names":[]}}
        index = root / "Library.json"
        index.write_bytes(json.dumps({"initialized":True,"recordings":[record]}).encode())
        env = dict(os.environ, HOME=tmp, XDG_CACHE_HOME=str(home/"cache"), XDG_CONFIG_HOME=str(home/"config"),
                   XDG_DATA_HOME=str(home/"data"), LC_ALL="C.UTF-8", GSETTINGS_BACKEND="memory", GTK_A11Y="none",
                   GSK_RENDERER="cairo", ZVUKOPIS_LIBRARY=str(root), ZVUKOPIS_NO_NETWORK="1", APPIMAGE_EXTRACT_AND_RUN="1")
        env.pop("ZVUKOPIS_RESOURCES",None)
        # Explicitly fail any external FFmpeg fallback by an AppImage.
        if args.app.suffix == ".AppImage":
            for tool in ("ffmpeg","ffprobe"):
                (home/tool).write_text("#!/bin/sh\nexit 55\n")
                (home/tool).chmod(0o700)
            env["PATH"] = tmp + ":" + env["PATH"]
        if args.queue_result:
            env["GTK_A11Y"] = "atspi"
            env["PULSE_SERVER"] = f"unix:{home}/no-physical-audio"
        other = None
        wm = sp.Popen(["openbox"],env=env,stdout=sp.DEVNULL,stderr=sp.DEVNULL)
        app = sp.Popen([args.app.resolve()],env=env,cwd=home,stdout=sp.DEVNULL,
                       stderr=None if args.queue_result else sp.DEVNULL)
        try:
            win = sp.check_output(["xdotool","search","--onlyvisible","--sync","--class","^zvukopis(-linux)?$"],
                                  text=True,timeout=60,env=env).splitlines()[-1]
            if args.queue_result:
                other = enter_queue(args.queue_result, win, index, args.shots, env)
            deadline = time.monotonic()+180
            while True:
                current = json.loads(index.read_bytes())["recordings"][0]
                if current["status"] == "Готово":
                    break
                if app.poll() is not None or current["status"] == "Ошибка" or time.monotonic() >= deadline:
                    raise AssertionError("Packaged recognition failed")
                time.sleep(.25)
            phrases = current["transcript"]["phrases"]
            digest = hashlib.sha256("\n".join(p["text"] for p in phrases).encode()).hexdigest()
            assert len(phrases)==11 and sum(len(p.get("wordStarts",[])) for p in phrases)==79
            assert digest=="5bd0a571316bf46fa9ac28137bb583410b7e5ade5a3d2f8ac404a8e3e63bc5a0"
            folder = root/"Media"/str(uid).upper()
            assert (folder/"media.mp3").read_bytes() == sample.read_bytes()
            assert (folder/"wave.bin").stat().st_size > 0
            if args.queue_result:
                verify_queue(args.queue_result, win, args.shots)
            sp.run(["xdotool","windowactivate","--sync",win,"key","alt+F4"],env=env,check=True,timeout=10)
            assert app.wait(30)==0
            print("OK packaged offline import: 11 phrases, 79 words, matching text and media, wave.bin")
        finally:
            if other is not None and other.poll() is None:
                other.terminate()
                other.wait(8)
            if app.poll() is None:
                app.terminate()
                app.wait(10)
            wm.terminate()
            wm.wait(10)


if __name__ == "__main__":
    main()
