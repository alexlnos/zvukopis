#!/usr/bin/env python3
"""Exercise the GTK timeline using a private X display, D-Bus and synthetic media."""
import argparse
import json
import os
from pathlib import Path
import subprocess as sp
import tempfile
import time
import uuid


def fixture(env, worker, root):
    def request(action, **payload):
        data = json.loads(sp.check_output([worker], env=env, timeout=30,
                                        input=json.dumps(dict(action=action, **payload)).encode()))
        assert data["ok"], data.get("error")
        return data["value"]

    uid = str(uuid.uuid4())
    folder = Path(request("begin", session=dict(id=uid, source="Только звук", title="Timeline",
                                                project=None, created=time.time(), language="ru",
                                                model="gigaam-v4-e2e-rnnt", transcribe=False,
                                                diarize=False)))
    assert folder.resolve() == root / "Captures" / uid
    sp.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "sine=f=500:r=16000:d=20",
            "-c:a", "aac", folder / "meeting.mp4"], check=True, timeout=25, env=env)
    record = request("finish", id=uid)
    phrases = [dict(id=str(uuid.uuid4()), start=t, end=t + 3, speaker=i % 2,
                    text=f"Line {i + 1}", wordStarts=[t + 0.1, t + 1.1], manualSpeaker=True)
               for i, t in enumerate([1, 6, 11, 16])]
    record.update(diarize=True, transcript=dict(names=["Anna", "Alex"], phrases=phrases))
    (root / "Library.json").write_text(json.dumps(dict(recordings=[record], initialized=True)))
    assert request("ack", id=uid)
    return phrases


def exercise(exe, root, env, shots):
    original = fixture(env, exe.with_name("zvuk-worker"), root)

    def phrases():
        return json.loads((root / "Library.json").read_bytes())["recordings"][0]["transcript"]["phrases"]

    def x(*args):
        return sp.check_output(["xdotool", *map(str, args)], text=True, env=env, timeout=15).strip()

    def snapshot(name):
        if shots:
            sp.run(["import", "-window", "root", shots / (name + ".png")], env=env, timeout=8, check=True)

    def check(condition, step):
        deadline = time.monotonic() + 5
        while time.monotonic() < deadline:
            if condition(phrases()):
                time.sleep(.25)
                return
            time.sleep(.12)
        raise AssertionError((step, phrases()))

    def handles():
        # Locate the two solid blue grips by their height, independent of the
        # GTK theme, font width or the exact position of the zoom controls.
        geom = dict(line.split("=", 1) for line in x("getwindowgeometry", "--shell", win).splitlines())
        left, top, width, height = [int(geom[k]) for k in ("X", "Y", "WIDTH", "HEIGHT")]
        sw, sh = map(int, x("getdisplaygeometry").split())
        left = max(0, left)
        width = min(sw - left, width)
        bottom = min(sh, top + height)
        rows = 132
        pixels = sp.check_output(["import", "-window", "root", "-crop",
                                  f"{width}x{rows}+{left}+{bottom-rows}", "+repage",
                                  "-depth", "8", "rgb:-"], env=env, timeout=10)
        assert len(pixels) == width * rows * 3
        hit = {}
        for offset in range(0, len(pixels), 3):
            r, g, b = pixels[offset:offset + 3]
            if 30 <= r <= 36 and 88 <= g <= 96 and 200 <= b <= 208:
                y, col = divmod(offset // 3, width)
                hit.setdefault(col, []).append(y)
        columns = sorted(c for c, v in hit.items() if len(v) >= 38)
        assert len(columns) >= 4 and columns[-1] - columns[0] > 50, ("timeline handles", geom, columns)
        return left + columns[0] + 3, left + columns[-1] - 3, bottom - rows + min(hit[columns[0]]) + 27

    wm = sp.Popen(["openbox"], env=env)
    app = None
    try:
        time.sleep(.7)
        app = sp.Popen([exe], env=env)
        win = x("search", "--sync", "--onlyvisible", "--class", "^zvukopis(-linux)?$").splitlines()[-1]
        x("windowactivate", "--sync", win, "sleep", 1, "mousemove", 400, 230, "click", 1, "sleep", 1)
        deadline = time.monotonic() + 6
        while True:
            try:
                a, b, y = handles()
                break
            except AssertionError:
                if time.monotonic() >= deadline:
                    raise
                time.sleep(.15)
        snapshot("timeline")
        scale = (b - a) / 3
        print("Handles", a, b, y, flush=True)

        def at(seconds):
            return round(a + (seconds - 1) * scale)

        def drag(start, end):
            x("mousemove", start, y, "sleep", .1, "mousedown", 1, "sleep", .12,
              "mousemove", end, y, "sleep", .32)

        def trimmed(data):
            return len(data) == 4 and abs(data[0]["end"] - 3.) < .08 and data[1:] == original[1:]

        x("mousemove", b, y, "click", 1, "sleep", .3, "key", "Left")
        check(lambda d: abs(d[0]["end"] - 3.95) < .001 and d[1:] == original[1:], "50 ms edge")
        x("key", "ctrl+z")
        check(lambda d: d == original, "undo 50 ms")
        print("OK arrow trims exactly 50 ms, undo restores words and timing", flush=True)
        drag(b, at(3))
        assert phrases() == original, "preview committed before release"
        snapshot("drag")
        x("mouseup", 1)
        check(trimmed, "edge drag")
        for key, check_fn in [("ctrl+z", lambda d: d == original), ("ctrl+shift+z", trimmed),
                              ("ctrl+z", lambda d: d == original)]:
            x("key", key)
            check(check_fn, key)
        drag(a, at(1.8))
        x("key", "Escape", "sleep", .2, "mouseup", 1, "sleep", .35)
        assert phrases() == original
        handles()
        print("OK edge preview, drag, undo/redo and Esc cancellation", flush=True)

        for method in ["drag", "shift", "disjoint"]:
            if method == "drag":
                drag(at(2), at(12))
                x("mouseup", 1)
            elif method == "disjoint":
                x("mousemove", at(2), y, "click", 1, "sleep", .3, "keydown", "Control_L",
                  "mousemove", at(2), y, "click", 1, "mousemove", at(12), y, "click", 1,
                  "keyup", "Control_L", "sleep", .35)
                snapshot("disjoint")
                x("key", "Return", "sleep", .4)
                assert phrases() == original
                x("key", "Tab", "Tab", "Return", "sleep", .5)
            else:
                x("mousemove", at(2), y, "click", 1, "sleep", .3, "keydown", "Shift_L",
                  "mousemove", at(12), y, "click", 1, "keyup", "Shift_L")
            time.sleep(.45)
            snapshot("range-" + method)
            x("key", "Return", "sleep", .6)
            snapshot("confirm-" + method)
            assert phrases() == original
            # AdwAlertDialog initially focuses the confirm button on Ubuntu.
            # Click it in the centred dialog instead of relying on tab order.
            geometry = dict(line.split("=", 1) for line in
                            x("getwindowgeometry", "--shell", win).splitlines())
            cx = int(geometry["X"]) + int(geometry["WIDTH"]) // 2
            cy = int(geometry["Y"]) + int(geometry["HEIGHT"]) // 2
            x("mousemove", cx + 75, cy + 67, "sleep", .15, "click", 1)
            check(lambda d: len(d) == 2, "merge " + method)
            snapshot("merged-" + method)
            merged, tail = phrases()
            assert tail == original[3] and merged["id"] == original[0]["id"]
            assert merged["text"] == "Line 1 Line 2 Line 3" and merged["end"] == 14
            assert merged["speaker"] == 0 and merged["manualSpeaker"]
            assert merged["wordStarts"] == [t for p in original[:3] for t in p["wordStarts"]]
            x("key", "ctrl+z")
            check(lambda d: d == original, "undo merge " + method)
            print("OK", method, "three-phrase merge, words, speakers, IDs and undo", flush=True)
        x("key", "alt+F4")
        assert app.wait(timeout=12) == 0
    except Exception:
        snapshot("failure")
        raise
    finally:
        for proc in (app, wm):
            if proc and proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=10)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("executable", type=Path, help="zvukopis-linux beside zvuk-worker")
    parser.add_argument("--shots", type=Path, help="new folder for private-display checkpoints")
    args = parser.parse_args()
    if (os.environ.get("ZV_TEST_PRIVATE_DISPLAY") != "1" or
            not os.environ.get("DBUS_SESSION_BUS_ADDRESS") or not __debug__):
        parser.error("Run under private Xvfb and dbus-run-session with ZV_TEST_PRIVATE_DISPLAY=1")
    repo = Path(__file__).resolve().parents[3]
    if args.shots:
        args.shots.mkdir(mode=0o700)
    with tempfile.TemporaryDirectory(prefix="zv-timeline-") as temp:
        home = Path(temp).resolve()
        root = home / "library"
        root.mkdir()
        env = dict(os.environ, HOME=temp, XDG_CONFIG_HOME=str(home / "config"),
                   XDG_CACHE_HOME=str(home / "cache"), XDG_DATA_HOME=str(home / "share"),
                   ZVUKOPIS_LIBRARY=str(root), ZVUKOPIS_RESOURCES=str(repo / "Resources"),
                   ZVUKOPIS_NO_NETWORK="1", GSETTINGS_BACKEND="memory", GSK_RENDERER="cairo",
                   GTK_A11Y="none", LC_ALL="C.UTF-8")
        exercise(args.executable.resolve(strict=True), root, env, args.shots)


if __name__ == "__main__":
    main()
