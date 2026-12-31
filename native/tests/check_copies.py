#!/usr/bin/env python3
"""Exercise the actual desktop copy transaction without ever calling system Trash."""
from argparse import ArgumentParser
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import uuid
import wave


def details(path):
    stat = path.stat()
    return dict(volume=stat.st_dev, inode=stat.st_ino, size=stat.st_size,
                modified=stat.st_mtime - 978307200)


def sha(path):
    return hashlib.sha256(path.read_bytes()).hexdigest()


def check(worker, base, video):
    root = base / "library"
    uid = str(uuid.uuid4())
    folder = root / "Media" / uid.upper()
    folder.mkdir(parents=True)
    raw = base / "запись #1.wav"
    with wave.open(str(raw), "wb") as audio:
        audio.setparams((1, 2, 48000, 0, "NONE", "not compressed"))
        audio.writeframes(b"\x00\x08\x00\xf8" * (48000 * 3 // 2))
    source = raw
    if video:
        source = base / "видео №1.mkv"
        subprocess.run(["ffmpeg", "-v", "error", "-nostdin", "-i", raw, "-f", "lavfi",
                        "-i", "testsrc2=size=320x180:rate=24:duration=3", "-c:v", "ffv1",
                        "-c:a", "copy", source], check=True, timeout=60)
    copy = folder / ("media" + source.suffix)
    shutil.copyfile(source, copy)
    old = dict(filename=copy.name, video=video, duration=3, compressed=False, extraTracks=False,
               original=details(source), copy=details(copy), originalDigest=sha(source),
               copyDigest=sha(copy), standardMP4=False)
    row = dict(id=uid, title="Test", created=0, source=source.as_uri(), language="ru",
               model="gigaam-v4-e2e-rnnt", diarize=False, wantsMinutes=False, media=old,
               status="Готово", originalMoved=False)
    index = root / "Library.json"

    def save(*others):
        index.write_bytes(json.dumps({"recordings": [row, *others]}).encode())

    def run(action, expected=True, **kw):
        result = subprocess.run([worker], input=json.dumps(dict(action=action, id=uid, **kw)).encode(),
                                check=True, timeout=60, env=dict(os.environ, ZVUKOPIS_LIBRARY=str(root),
                                ZVUKOPIS_NO_NETWORK="1"), capture_output=True)
        data = json.loads(result.stdout)
        assert data["ok"] is expected, (action, data.get("error"))
        return data.get("value")

    save()
    info = run("media_info")
    assert info["canTrash"] and info["canReduce"] and info["copyMatches"]
    run("reduce_copy", False)
    run("verify_trash", False)
    old["extraTracks"] = True
    save()
    run("verify_trash", False, confirmed=True)
    old["extraTracks"] = False
    save(dict(row, id=str(uuid.uuid4()), media=None, status="Черновик"))
    run("verify_trash", False, confirmed=True)
    save()
    assert Path(run("verify_trash", confirmed=True)) == source
    before = index.read_bytes()
    new = run("reduce_copy", confirmed=True)
    current = folder / new["filename"]
    assert current.stat().st_size < copy.stat().st_size
    assert new["standardMP4"] and new["compressed"] and new["video"] is video
    assert sha(current) == new["copyDigest"] and sha(source) == new["originalDigest"]
    run("finish_copy", False, previous=old)
    assert index.read_bytes() == before and copy.exists()
    row["media"] = new
    save()
    run("finish_copy", False, previous=dict(old, filename="../media.wav"))
    assert copy.exists()
    assert run("finish_copy", previous=old)
    assert not copy.exists() and current.exists() and source.exists()
    assert not run("media_info")["canReduce"]
    assert Path(run("verify_trash", confirmed=True)) == source
    # Same byte count and modification time must not defeat the second hash.
    for target in [source, current]:
        stat = target.stat()
        original = target.read_bytes()
        target.write_bytes(b"Z" + original[1:])
        os.utime(target, ns=(stat.st_atime_ns, stat.st_mtime_ns))
        run("verify_trash", False, confirmed=True)
        target.write_bytes(original)
        os.utime(target, ns=(stat.st_atime_ns, stat.st_mtime_ns))
    assert Path(run("verify_trash", confirmed=True)) == source
    print("OK", "video" if video else "audio", "copy, commit, corruption, shared source, Trash guards")


if __name__ == "__main__":
    args = ArgumentParser()
    args.add_argument("worker", type=Path)
    worker = args.parse_args().worker.resolve(strict=True)
    for mode in [False, True]:
        with tempfile.TemporaryDirectory(prefix="zv-copy-") as d:
            check(worker, Path(d).resolve(), mode)
