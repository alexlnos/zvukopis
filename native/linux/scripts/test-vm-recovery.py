#!/usr/bin/env python3
"""Two-stage durability test for a disposable Linux guest, without a live device.

Run write with a new directory on a persistent guest disk. After READY the
test harness can suspend/resume the guest or interrupt its power. Run verify
after boot with the same directory. This script never controls the host or VM.
"""
import argparse
import fcntl
import hashlib
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import time
import uuid

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from capture_guard import Checkpoints, WARN_BYTES

parser = argparse.ArgumentParser()
parser.add_argument("step", choices=("write", "verify"))
parser.add_argument("worker", type=Path)
parser.add_argument("root", type=Path)
args = parser.parse_args()
if not __debug__:
    parser.error("Assertions are required.")
worker, root = args.worker.resolve(strict=True), args.root.resolve()
env = dict(os.environ, ZVUKOPIS_LIBRARY=str(root), ZVUKOPIS_NO_NETWORK="1")
ticket = root / "synthetic-test.json"
boot = Path("/proc/sys/kernel/random/boot_id").read_text().strip()


def request(action, **kwargs):
    raw = sp.check_output([worker], env=env, cwd=root, timeout=180,
                          input=json.dumps(dict(action=action, **kwargs)).encode())
    response = json.loads(raw)
    assert response["ok"], response.get("error")
    return response["value"]


if args.step == "write":
    root.mkdir(mode=0o700)
    uid = str(uuid.uuid4())
    with ticket.open("x") as file:
        json.dump(dict(boot=boot, uid=uid), file)
        file.flush()
        os.fsync(file.fileno())
    folder = Path(request("begin", session=dict(
        id=uid, title="Synthetic test", source="Экран", project=None,
        created=time.time() - 978307200, model="gigaam-v4-e2e-rnnt",
        language="ru", transcribe=False, diarize=False)))
    assert folder == root / "Captures" / uid
    with (folder / "writer.lock").open("w") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        cp = Checkpoints(folder, True)
        proc = sp.Popen(["ffmpeg", "-nostdin", "-y", "-loglevel", "error",
                         "-re", "-f", "lavfi", "-i", "testsrc2=size=320x180:rate=15",
                         "-re", "-f", "lavfi", "-i", "sine=frequency=500:sample_rate=48000",
                         "-t", "300", "-c:v", "libx264", "-preset", "ultrafast", "-g", "15",
                         "-c:a", "aac", "-flush_packets", "1", "-cluster_time_limit", "700",
                         "-live", "1", "-f", "matroska", cp.path])
        start, flushed = time.monotonic(), 0
        try:
            while proc.poll() is None:
                margin = cp.poll(time.monotonic() - start)
                if margin is not None:
                    assert margin > WARN_BYTES
                    flushed += 1
                    print("READY" if flushed >= 3 else "sync", flushed,
                          "bytes", cp.path.stat().st_size, flush=True)
                time.sleep(.2)
            assert proc.returncode == 0
        finally:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(20)
            cp.close()
else:
    ticket_data = json.loads(ticket.read_bytes())
    uid = str(uuid.UUID(ticket_data["uid"]))
    assert not (root / "Library.json").exists()
    assert request("pending") == [uid]
    rec = request("finish", id=uid)
    path = root / "Media" / uid.upper() / "media.mp4"
    assert rec["id"] == uid and rec["media"]["video"] and rec["media"]["duration"] > 4
    assert hashlib.sha256(path.read_bytes()).hexdigest() == rec["media"]["copyDigest"]
    sp.run(["ffmpeg", "-nostdin", "-v", "error", "-xerror", "-i", path,
            "-map", "0:v", "-map", "0:a", "-f", "null", "-"], check=True, timeout=150)
    assert request("finish", id=uid)["media"]["copyDigest"] == rec["media"]["copyDigest"]
    with (root / "Library.json").open("x") as file:
        json.dump(dict(recordings=[rec]), file)
        file.flush()
        os.fsync(file.fileno())
    assert request("ack", id=uid) and request("pending") == []
    assert not (root / "Captures" / uid).exists()
    print("OK new boot", boot != ticket_data["boot"], "seconds", rec["media"]["duration"],
          "audio and video decoded, digest matched, restart idempotent, session removed")
