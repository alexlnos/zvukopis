#!/usr/bin/env python3
"""Exercise a wall-clock GStreamer meeting without any live devices or desktop access."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import resource
import subprocess
import sys
import tempfile
import time
import uuid

parser = argparse.ArgumentParser()
parser.add_argument("worker", type=Path)
parser.add_argument("--seconds", type=int, default=7200)
args = parser.parse_args()
assert __debug__ and 5 <= args.seconds <= 14400
worker = args.worker.resolve(strict=True)
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location("capture", Path(__file__).resolve().parents[1] / "capture.py")
capture = importlib.util.module_from_spec(spec)
spec.loader.exec_module(capture)
gst = capture.Gst
gst.init(None)


def request(action, **kwargs):
    data = subprocess.check_output([worker], input=json.dumps(dict(action=action, **kwargs)).encode())
    reply = json.loads(data)
    assert reply["ok"], reply.get("error")
    return reply["value"]


with tempfile.TemporaryDirectory(prefix="zv-live-test-") as base:
    os.environ.update(ZVUKOPIS_LIBRARY=base, ZVUKOPIS_NO_NETWORK="1")
    session = dict(id=str(uuid.uuid4()), source="Экран", title="Test", project=None,
                   created=time.time(), model="gigaam-v4-e2e-rnnt", language="ru",
                   transcribe=False, diarize=False)
    folder = Path(request("begin", session=session))
    checkpoint = capture.Checkpoints(folder, True)
    pipe = capture.pipeline(True, True, False, True, test=True)
    video = pipe.get_by_name("videotestsrc0")
    video.set_property("pattern", "ball")
    assert pipe.get_by_name("audiotestsrc0") and not pipe.get_by_name("mic_input")
    pipe.get_by_name("file").set_property("location", str(checkpoint.path))
    bus = pipe.get_bus()
    event = gst.MessageType.ERROR | gst.MessageType.EOS
    assert pipe.set_state(gst.State.PLAYING) != gst.StateChangeReturn.FAILURE
    start = time.monotonic()
    next_log = 0
    try:
        while (elapsed := time.monotonic()-start) < args.seconds:
            margin = checkpoint.poll(elapsed)
            if margin is not None:
                assert margin > capture.WARN_BYTES
            if elapsed >= next_log:
                print(round(elapsed), "s", resource.getrusage(resource.RUSAGE_SELF).ru_maxrss,
                      "KiB peak RSS", checkpoint.path.stat().st_size, "bytes", flush=True)
                next_log += 60
            msg = bus.timed_pop_filtered(gst.SECOND//5, event)
            assert not msg, msg.parse_error() if msg.type == gst.MessageType.ERROR else "unexpected EOS"
            # Drain normal level notifications too, just as the GUI bus watch does.
            while bus.pop():
                pass
        pipe.send_event(gst.Event.new_eos())
        assert bus.timed_pop_filtered(10*gst.SECOND, event).type == gst.MessageType.EOS
    finally:
        pipe.set_state(gst.State.NULL)
        checkpoint.close()
    record = request("finish", id=session["id"])
    assert abs(record["media"]["duration"]-elapsed) < 1.0
    path = Path(base) / "Media" / session["id"].upper() / "media.mp4"
    streams = json.loads(subprocess.check_output(["ffprobe", "-v", "error", "-show_streams", "-of", "json", path]))["streams"]
    ends = {s["codec_type"]: float(s["start_time"]) + float(s["duration"]) for s in streams}
    assert abs(ends["audio"]-ends["video"]) < .25, ends
    (Path(base)/"Library.json").write_text(json.dumps({"recordings":[record]}))
    assert request("ack", id=session["id"]) and not folder.exists()
    print("OK wall-clock", elapsed, ends, "cleanup OK", flush=True)
