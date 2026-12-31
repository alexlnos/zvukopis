#!/usr/bin/env python3
"""Open 10k synthetic cards and recover an interrupted recording through GTK."""
import argparse
import json
import os
from pathlib import Path
import subprocess as sp
import tempfile
import time
import uuid


def exercise(app, root):
    env = dict(os.environ, HOME=str(root), XDG_CONFIG_HOME=str(root / "config"),
               XDG_CACHE_HOME=str(root / "cache"), ZVUKOPIS_LIBRARY=str(root),
               ZVUKOPIS_RESOURCES=str(Path(__file__).resolve().parents[3] / "Resources"),
               ZVUKOPIS_NO_NETWORK="1", GSK_RENDERER="cairo", GSETTINGS_BACKEND="memory",
               GTK_A11Y="none")
    worker = app.with_name("zvuk-worker")
    index = root / "Library.json"
    projects = [dict(id=str(uuid.uuid4()), name=f"Проект {i}", color=i % 8) for i in range(100)]
    ids = [str(uuid.uuid4()) for _ in range(10_000)]
    records = [dict(id=uid, title=f"Встреча {i:05}", created=750000000 + i, status="Готово",
                    source=(root / f"{i}.mp4").as_uri(), projectID=projects[i % 100]["id"],
                    model="gigaam-v4-e2e-rnnt", language="ru", diarize=False, wantsMinutes=False,
                    favorite=i % 10 == 0, transcript=dict(names=[], phrases=[
                        dict(id=str(uuid.uuid4()), start=0., end=1., text=f"Тема {i:05}", speaker=0)]))
               for i, uid in enumerate(ids)]
    index.write_text(json.dumps(dict(initialized=True, projects=projects, recordings=records)))
    uid = str(uuid.uuid4())
    session = dict(id=uid, source="Только звук", title="Crash fixture", project=projects[19]["id"],
                   created=time.time(), model="gigaam-v4-e2e-rnnt", language="ru",
                   transcribe=False, diarize=False)
    reply = json.loads(sp.check_output([worker], input=json.dumps(dict(action="begin", session=session)).encode(),
                                      env=env, timeout=20))
    folder = Path(reply["value"])
    assert folder == root / "Captures" / uid
    sp.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", "sine=frequency=523:duration=5",
            "-c:a", "libopus", "-cluster_time_limit", "500", "-live", "1", folder / "capture.mkv"],
           check=True, timeout=30)
    with (folder / "capture.mkv").open("r+b") as raw:
        raw.truncate(raw.seek(0, 2) * 4 // 5)

    def x(*cmd):
        return sp.check_output(["xdotool", *cmd], text=True, timeout=35, env=env).strip()

    wm = sp.Popen(["openbox"], env=env)
    try:
        time.sleep(.6)
        for launch in (1, 2):
            start = time.monotonic()
            proc = sp.Popen([app], cwd=root, env=env)
            try:
                win = x("search", "--sync", "--onlyvisible", "--class", "^zvukopis(-linux)?$").splitlines()[-1]
                x("windowactivate", "--sync", win)
                while folder.exists() and time.monotonic() - start < 50:
                    assert proc.poll() is None
                    time.sleep(.15)
                assert not folder.exists(), "recovery marker still present"
                x("key", "--clearmodifiers", "alt+F4")
                assert proc.wait(timeout=15) == 0
            finally:
                if proc.poll() is None:
                    proc.terminate()
                    proc.wait(timeout=10)
            result = json.loads(index.read_bytes())
            items = result["recordings"]
            assert [r["id"] for r in items] == [*ids, uid]
            recovered = items[-1]
            assert recovered["status"] == "Готово" and recovered["projectID"] == session["project"]
            assert 3 < recovered["media"]["duration"] < 5 and len(result["projects"]) == 100
            assert items[9999]["transcript"]["phrases"][0]["text"] == "Тема 09999"
            assert len(list((root / "Media").rglob("*.mp4"))) == 1
            print(f"OK GTK launch {launch}, 10000 existing records intact, 1 recovered meeting, normal exit")
    finally:
        wm.terminate()
        wm.wait(timeout=10)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("executable", type=Path)
    args = parser.parse_args()
    if not __debug__ or os.environ.get("ZV_TEST_PRIVATE_DISPLAY") != "1" or not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        parser.error("Use private Xvfb and dbus-run-session with ZV_TEST_PRIVATE_DISPLAY=1")
    with tempfile.TemporaryDirectory(prefix="zv-gallery-") as directory:
        exercise(args.executable.resolve(strict=True), Path(directory).resolve())
