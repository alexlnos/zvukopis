#!/usr/bin/env python3
"""Synthetic >4 GiB media, streamed digest, recovery, waveform and index commit."""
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


def digest(path):
    with path.open("rb") as source:
        return hashlib.file_digest(source, "sha256").hexdigest()


def check(worker, root):
    env = dict(os.environ, ZVUKOPIS_LIBRARY=str(root), ZVUKOPIS_NO_NETWORK="1")
    uid = str(uuid.uuid4())

    def request(action, **params):
        result = subprocess.check_output([worker], env=env, timeout=1800, cwd=root,
                                         input=json.dumps(dict(action=action, **params)).encode())
        reply = json.loads(result)
        assert reply["ok"], reply.get("error")
        return reply["value"]

    assert shutil.disk_usage(root).free > 14 * 2**30
    sample = root / "generated.mp4"
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i",
                    "testsrc2=s=1920x1080:r=24:d=4", "-f", "lavfi", "-i", "sine=f=550:d=4",
                    "-c:v", "libx264", "-threads", "4", "-preset", "ultrafast", "-crf", "0",
                    "-c:a", "aac", sample], check=True, timeout=90)
    session = dict(id=uid, project=None, title="Synthetic", source="Экран", created=time.time(),
                   model="gigaam-v4-e2e-rnnt", language="ru", transcribe=False, diarize=False)
    folder = Path(request("begin", session=session))
    media = folder / "meeting.mp4"
    loops = (2**32 + 32 * 2**20) // sample.stat().st_size
    subprocess.run(["ffmpeg", "-nostdin", "-v", "error", "-stream_loop", str(loops), "-i", sample,
                    "-c", "copy", "-movflags", "frag_keyframe+empty_moov+default_base_moof",
                    media], check=True, timeout=900)
    length = media.stat().st_size
    assert length > 2**32, length
    checksum = digest(media)
    print("Generated", length, "bytes", flush=True)
    record = request("finish", id=uid)
    assert record["media"]["video"] and record["media"]["copyDigest"] == checksum
    output = root / "Media" / uid.upper() / "media.mp4"
    assert output.stat().st_size == length and digest(output) == checksum
    assert output.with_name("wave.bin").stat().st_size > 0
    index = root / "Library.json"
    index.write_text(json.dumps({"recordings":[record]}), encoding="utf-8")
    assert request("ack", id=uid) and not folder.exists()
    assert request("media_info", id=uid)["copyMatches"]
    print("OK >4 GiB 1080p MP4, duration", record["media"]["duration"], "digest, waveform and cleanup")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("worker", type=Path)
    args = parser.parse_args()
    assert __debug__
    with tempfile.TemporaryDirectory(prefix="zv-large-") as tmp:
        check(args.worker.resolve(strict=True), Path(tmp))
