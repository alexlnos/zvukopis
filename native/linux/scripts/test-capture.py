#!/usr/bin/env python3
"""Exercise the recorder/muxer and recovery using only GStreamer test sources."""
import fcntl
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import time
import uuid


sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("capture", Path(__file__).resolve().parents[1] / "capture.py")
capture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(capture)
Gst = capture.Gst
Gst.init(None)
worker = Path(sys.argv[1]).resolve()

if sys.argv[2:] == ["--simulate-crash"]:
    # The parent supplies a new marker directory in a throwaway library.
    # Terminate this test writer after its first successful fdatasync. No EOS,
    # GTK shutdown or normal file close may assist the recovery.
    folder = Path(os.environ["ZV_TEST_CAPTURE_FOLDER"])
    lock = (folder / "writer.lock").open("wb")
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    checkpoints = capture.Checkpoints(folder, video=True)
    pipe = capture.pipeline(True, True, False, True, test=True)
    pipe.get_by_name("file").set_property("location", str(checkpoints.path))
    assert pipe.set_state(Gst.State.PLAYING) != Gst.StateChangeReturn.FAILURE
    started = time.monotonic()
    while time.monotonic() - started < 8:
        if checkpoints.poll(time.monotonic() - started) is not None:
            assert checkpoints.path.stat().st_size > 1024
            os._exit(73)
        time.sleep(.05)
    raise AssertionError("no checkpoint")


def run(**request):
    output = subprocess.check_output([worker], input=json.dumps(request).encode())
    data = json.loads(output)
    if not data["ok"]:
        raise AssertionError(data["error"])
    return data["value"]


with tempfile.TemporaryDirectory(prefix="zv-native-") as temp:
    os.environ["ZVUKOPIS_LIBRARY"] = temp
    index = Path(temp) / "Library.json"
    library = {"recordings": []}
    for video, audio in ((False, True), (True, True), (True, False)):
        session = dict(id=str(uuid.uuid4()), source="Экран" if video else "Только звук",
                       title="Test", project=None, created=time.time(), model="gigaam-v4-e2e-rnnt",
                       transcribe=False, diarize=False, language="ru")
        folder = Path(run(action="begin", session=session))
        media = folder / "capture.mkv"
        pipe = capture.pipeline(video, audio, audio, True, test=True)
        try:
            pipe.get_by_name("file").set_property("location", str(media))
            bus = pipe.get_bus()
            for state in [Gst.State.PLAYING, Gst.State.PAUSED, Gst.State.PLAYING]:
                if pipe.set_state(state) == Gst.StateChangeReturn.FAILURE:
                    raise AssertionError("state change")
                pipe.get_state(5 * Gst.SECOND)
                time.sleep(.8)
                if audio:
                    pipe.get_by_name("mic").set_property("mute", True)
                else:
                    assert not pipe.get_by_name("mic") and not pipe.get_by_name("system")
            pipe.send_event(Gst.Event.new_eos())
            msg = bus.timed_pop_filtered(10 * Gst.SECOND, Gst.MessageType.ERROR | Gst.MessageType.EOS)
            if msg is None or msg.type != Gst.MessageType.EOS:
                raise AssertionError(msg.parse_error() if msg else "missing EOS")
        finally:
            pipe.set_state(Gst.State.NULL)
        assert run(action="pending") == [session["id"]]
        record = run(action="finish", id=session["id"])
        assert record["media"]["video"] == video and record["status"] == "Готово"
        assert 1.2 < record["media"]["duration"] < 2.25
        replay = run(action="finish", id=session["id"])
        assert replay["id"] == record["id"] and replay["media"]["copyDigest"] == record["media"]["copyDigest"]
        library["recordings"].append(record)
        index.write_text(json.dumps(library))
        assert run(action="ack", id=record["id"])
        assert not run(action="pending")
        print("OK: capture", session["source"], "pause, mute, MP4 and recovery")

    session.update(id=str(uuid.uuid4()), source="Экран")
    folder = Path(run(action="begin", session=session))
    child = subprocess.run([sys.executable, "-I", __file__, worker, "--simulate-crash"],
                           timeout=20, env=dict(os.environ, ZV_TEST_CAPTURE_FOLDER=str(folder)))
    assert child.returncode == 73 and run(action="pending") == [session["id"]]
    record = run(action="finish", id=session["id"])
    assert record["media"]["video"] and 1.8 < record["media"]["duration"] < 5
    library["recordings"].append(record)
    index.write_text(json.dumps(library))
    assert run(action="ack", id=record["id"]) and not run(action="pending")
    print("OK: abrupt exit after first checkpoint, recovered video seconds", record["media"]["duration"])

    # A streamable Matroska file should recover up to the last complete packet
    # even if the recorder process was lost before it could send EOS.
    session.update(id=str(uuid.uuid4()), source="Только звук")
    folder = Path(run(action="begin", session=session))
    partial = folder / "capture.mkv"
    subprocess.run(["ffmpeg","-nostdin","-v","error","-f","lavfi","-i","sine=frequency=300:duration=5",
                    "-c:a","libopus","-cluster_time_limit","500","-live","1",partial],check=True)
    with partial.open("r+b") as f:
        f.truncate(int(partial.stat().st_size * .82))
    record = run(action="finish", id=session["id"])
    assert 3.0 < record["media"]["duration"] < 4.6
    refused = subprocess.check_output([worker],input=json.dumps({"action":"ack","id":record["id"]}).encode())
    assert not json.loads(refused)["ok"] and partial.is_file()
    library["recordings"].append(record)
    index.write_text(json.dumps(library))
    assert run(action="ack",id=record["id"]) and not run(action="pending")
    print("OK: interrupted stream and cleanup only after index commit")
