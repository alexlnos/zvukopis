#!/usr/bin/env python3
"""Isolated GTK regression test: run via xvfb-run and a private D-Bus session."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import time
import uuid


def wait_for(condition, message, seconds=15):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
        if condition():
            return
        time.sleep(0.15)
    raise AssertionError(message)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("executable", type=Path)
    parser.add_argument("models", type=Path)
    args = parser.parse_args()
    if not os.environ.get("ZV_TEST_PRIVATE_DISPLAY"):
        parser.error("Use the private Xvfb invocation in native/linux/README.md")
    repo = Path(__file__).resolve().parents[3]
    source = repo / "Fixtures/meeting.mp3"
    assert hashlib.sha256(source.read_bytes()).hexdigest() == "07ae220532fd125861bfade2c493647bfb8ef76f9434389f42afd042ae431c5c"
    exe = args.executable.resolve()
    with tempfile.TemporaryDirectory(prefix="zvuk-gtk-") as tmp:
        d = Path(tmp)
        root = d / "library"
        root.mkdir()
        models = root / "Models"
        models.mkdir()
        for model in ("gigaam-v4-e2e-rnnt-Q8_0.gguf", "silero-vad-v6.2-F32.gguf"):
            (models / model).symlink_to((args.models / model).resolve(strict=True))
        index = root / "Library.json"
        fixture = json.loads((repo / "core/fixtures/library-v1.json").read_bytes())
        base = fixture["recordings"][0]
        # Slow the probe deterministically, leaving the actual ASR pipeline intact.
        probe = d / "ffprobe"
        probe.write_text('#!/bin/sh\nsleep 6\nexec /usr/bin/ffprobe "$@"\n')
        probe.chmod(0o700)
        env = dict(os.environ, HOME=tmp, XDG_CONFIG_HOME=str(d / "config"),
                   XDG_CACHE_HOME=str(d / "cache"), XDG_DATA_HOME=str(d / "share"),
                   GTK_A11Y="none", GSETTINGS_BACKEND="memory", GSK_RENDERER="cairo",
                   ZVUKOPIS_LIBRARY=str(root), ZVUKOPIS_RESOURCES=str(repo / "Resources"),
                   PATH=tmp + ":" + os.environ["PATH"])

        def pending():
            return dict(base, source=source.as_uri(), title="Pending", fileCreated=1,
                        status="В очереди", capture=None, diarize=False, id=str(uuid.uuid4()),
                        transcript={"phrases": [], "names": []})

        def records():
            return json.loads(index.read_bytes())["recordings"]

        def x(*cmd):
            return subprocess.check_output(["xdotool", *map(str, cmd)], env=env,
                                           timeout=15, text=True).strip()

        def click(px, py, delay=0.45):
            x("mousemove", px, py, "click", 1, "sleep", delay)

        def enter(shortcut, text):
            x("key", shortcut, "sleep", .15, "key", "ctrl+a", "type", "--delay", 12, text)

        def start(items):
            index.write_text(json.dumps(dict(fixture, recordings=items)))
            proc = subprocess.Popen([exe], env=env)
            window = x("search", "--sync", "--onlyvisible", "--class", "zvukopis-linux").splitlines()[-1]
            x("windowactivate", "--sync", window, "sleep", 0.6)
            return proc

        def stop(proc):
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=8)

        wm = subprocess.Popen(["openbox"], env=env)
        proc = None
        try:
            time.sleep(0.8)
            proc = start([pending()])
            click(400, 230)
            enter("ctrl+t", "Edited")
            x("key", "Return")
            wait_for(lambda: records()[0]["title"] == "Edited", "title was not saved", 3)
            assert records()[0]["status"] == "В очереди"
            wait_for(lambda: records()[0]["status"] == "Готово", "initial recognition failed", 90)
            time.sleep(0.6)
            x("key", "ctrl+z")
            wait_for(lambda: records()[0]["title"] == "Pending", "undo failed")
            ready = records()[0]
            assert ready["status"] == "Готово" and len(ready["transcript"]["phrases"]) == 11
            assert ready["media"]["originalDigest"] == ready["media"]["copyDigest"]
            print("OK: undo across recognition", flush=True)
            stop(proc)
            proc = start([ready, pending()])
            click(400, 230)
            enter("ctrl+t", "MyTitle")
            enter("ctrl+r", "MyText")
            assert records()[1]["status"] == "В очереди"
            wait_for(lambda: records()[1]["status"] == "Готово", "second recognition failed", 90)
            time.sleep(0.6)
            x("key", "ctrl+Return", "sleep", .75, "key", "ctrl+t", "sleep", .2, "key", "Return")
            wait_for(lambda: records()[0]["title"] == "MyTitle", "title draft was lost")
            assert records()[0]["transcript"]["phrases"][0]["text"] == "MyText"
            print("OK: concurrent draft and background recognition", flush=True)
            x("key", "Escape", "sleep", .45)
            subprocess.run([exe], env=env, timeout=12, check=True)
            assert len(x("search", "--onlyvisible", "--class", "zvukopis-linux").splitlines()) == 1
            print("OK: repeat activation reused the window", flush=True)
            fds = Path("/proc") / str(proc.pid) / "fd"
            def media_count():
                return sum(p.resolve().is_relative_to(root / "Media") for p in fds.iterdir())
            for _ in range(10):
                click(400, 230, 0.6)
                assert media_count() > 0, "player did not open the file"
                x("key", "Escape", "sleep", .45)
            wait_for(lambda: media_count() == 0, "media descriptor leaked", 5)
            print("OK: 10 editor cycles, no open media files")
        finally:
            if proc is not None:
                stop(proc)
            stop(wm)


if __name__ == "__main__":
    main()
