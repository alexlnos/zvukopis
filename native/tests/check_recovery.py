#!/usr/bin/env python3
"""Crash/restart regression against the real worker. Synthetic A/V, isolated data."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import subprocess as sp
import tempfile
import time
import uuid


def check(worker, root):
    env = dict(os.environ, ZVUKOPIS_LIBRARY=str(root), ZVUKOPIS_NO_NETWORK="1")

    def request(action, *, ok=True, **kwargs):
        data = json.loads(sp.check_output([worker], cwd=root, env=env, timeout=90,
                                         input=json.dumps(dict(action=action, **kwargs)).encode()))
        assert data["ok"] == ok, (action, data.get("error"))
        return data.get("value")

    uid = str(uuid.uuid4())
    session = dict(id=uid, source="Экран", title="Checkpoint", project=None, created=time.time(),
                   model="gigaam-v4-e2e-rnnt", language="ru", transcribe=False, diarize=False)
    folder = Path(request("begin", session=session))
    movie = folder / "meeting.mp4"
    sp.run(["ffmpeg", "-v", "error", "-nostdin", "-f", "lavfi", "-i",
            "testsrc2=size=160x90:rate=10:duration=7", "-f", "lavfi", "-i",
            "sine=frequency=500:duration=7", "-c:v", "libx264", "-g", "10", "-bf", "0",
            "-c:a", "aac", "-movflags", "frag_keyframe+empty_moov+default_base_moof",
            movie], timeout=60, check=True)
    data = movie.read_bytes()
    boxes = []
    pos = 0
    while pos + 8 <= len(data):
        size = int.from_bytes(data[pos:pos + 4], "big")
        assert 8 <= size <= len(data) - pos
        if data[pos + 4:pos + 8] == b"mdat":
            boxes.append((pos, size))
        pos += size
    assert len(boxes) >= 6
    # A partial first fragment must never be committed as a successful recording.
    offset, size = boxes[0]
    movie.write_bytes(data[:offset + size // 2])
    request("finish", id=uid, ok=False)
    assert request("pending") == [uid]
    # Simulate a power loss during the last mdat and a later interrupted repair.
    offset, size = boxes[-1]
    torn = data[:offset + size // 2]
    movie.write_bytes(torn)
    (folder / "prefix.mp4").write_bytes(b"stale partial copy")
    if os.name == "posix":
        import fcntl
        with (folder / "writer.lock").open("wb") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            request("finish", id=uid, ok=False)
            assert movie.read_bytes() == torn
    record = request("finish", id=uid)
    path = root / "Media" / uid.upper() / "media.mp4"
    assert 5.8 < record["media"]["duration"] < 6.3, record["media"]
    assert path.read_bytes() == data[:sum(boxes[-2])]
    assert hashlib.sha256(path.read_bytes()).hexdigest() == record["media"]["copyDigest"]
    sp.run(["ffmpeg", "-v", "error", "-nostdin", "-xerror", "-i", path,
            "-map", "0:v", "-map", "0:a", "-f", "null", "-"], check=True, timeout=60)
    request("ack", id=uid, ok=False)
    assert movie.read_bytes() == torn
    # Restart after file promotion, then again after the index was committed.
    replay = request("finish", id=uid)
    assert replay["id"] == uid and replay["media"]["copyDigest"] == record["media"]["copyDigest"]
    index = root / "Library.json"
    committed = json.dumps({"recordings": [record]})
    index.write_text(committed, encoding="utf-8")
    assert request("pending") == [uid]
    if os.name == "posix":
        # Even a matching index and checksum cannot authorize cleanup while
        # another process still owns the recording.
        with (folder / "writer.lock").open("ab") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            request("ack", id=uid, ok=False)
            assert movie.read_bytes() == torn and request("pending") == [uid]
    with path.open("ab") as out:
        out.write(b"corrupt")
    request("ack", id=uid, ok=False)
    assert movie.read_bytes() == torn
    path.write_bytes(data[:sum(boxes[-2])])
    assert request("ack", id=uid) and not request("pending")
    assert not folder.exists() and index.read_text(encoding="utf-8") == committed
    assert list(root.rglob("*.mp4")) == [path]
    print("OK torn fragmented MP4, last complete video and audio, restart, digest and commit")

    uid = str(uuid.uuid4())
    session.update(id=uid, source="Только звук", transcribe=True)
    folder = Path(request("begin", session=session))
    (folder / "capture.pcm").write_bytes(bytes(192_000))
    (folder / "meeting.mp4").touch()
    (folder / "recovered.mp4").write_bytes(b"interrupted conversion")
    audio = request("finish", id=uid)
    assert .99 <= audio["media"]["duration"] < 1.1
    assert audio["status"] == "Готово"
    assert set((root / "Media" / uid.upper() / "wave.bin").read_bytes()) == {0}
    assert (folder / "capture.pcm").stat().st_size == 192_000
    index.write_text(json.dumps({"recordings": [record, audio]}), encoding="utf-8")
    assert request("ack", id=uid) and not request("pending")
    print("OK silent input recovered after interrupted conversion, no empty ASR job")

    # Silent video, optional microphone from t=1.25 s, and an existing loopback track.
    from array import array
    import math
    for late, system, extra in [(False, False, False), (True, False, False), (True, True, False),
                                (False, False, True), (True, False, True)]:
        uid = str(uuid.uuid4())
        session.update(id=uid, source="Окно", transcribe=True)
        folder = Path(request("begin", session=session))
        movie = folder / "meeting.mp4"
        cmd = ["ffmpeg", "-v", "error", "-nostdin", "-f", "lavfi", "-i",
               "testsrc2=size=160x90:rate=10:duration=3"]
        if system or extra:
            cmd.extend(["-f", "lavfi", "-i", "sine=frequency=500:duration=3", "-c:a", "aac"])
        if not system:
            (folder / "silent.video").write_text("1")
        sp.run(cmd+["-c:v", "libx264", "-g", "10", "-bf", "0", "-movflags",
                    "frag_keyframe+empty_moov+default_base_moof", movie], check=True, timeout=30)
        if late:
            (folder / "microphone.ms").write_text("1250", encoding="ascii")
            sp.run(["ffmpeg", "-v", "error", "-f", "lavfi", "-i", "sine=f=900:d=1", "-ac", "2",
                    "-ar", "48000", "-f", "s16le", folder / "capture.pcm"], check=True, timeout=30)
        r = request("finish", id=uid)
        assert r["media"]["video"] and abs(r["media"]["duration"]-3) < .1
        assert (r["status"] == "Готово") == (not late)
        path = root / "Media" / uid.upper() / "media.mp4"
        x = array("h", sp.check_output(["ffmpeg", "-v", "error", "-i", path, "-ac", "1",
                                        "-ar", "16000", "-f", "s16le", "-"]))
        def tone(at, hz):
            seg = x[int(at*16000):int(at*16000)+1600]
            return abs(sum(v*complex(math.cos(i*hz*math.pi/8000), math.sin(i*hz*math.pi/8000))
                           for i, v in enumerate(seg))) / len(seg)
        assert tone(1.1,900) < 15 and tone(2.4,900) < 15
        assert (tone(1.3,900) > 500) == late
        assert all((tone(t,500) > 500) == system for t in (.5, 1.6, 2.7))
        index.write_text(json.dumps({"recordings":[r]}),encoding="utf-8")
        assert request("ack", id=uid) and not folder.exists()
    print("OK silent screen, microphone enabled at 1.25 seconds, mixed audio, no leftover sources")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("worker", type=Path)
    args = parser.parse_args()
    if not __debug__:
        parser.error("Enable Python assertions")
    with tempfile.TemporaryDirectory(prefix="zv-recovery-") as folder:
        check(args.worker.resolve(strict=True), Path(folder).resolve())
