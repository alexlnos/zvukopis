#!/usr/bin/env python3
"""Accelerated offline A/V regression. No capture devices, screen or user library."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import subprocess as sp
import tempfile
import time
import uuid


def generate(path, seconds):
    # One flash and simultaneous tone per minute, including the last minute.
    # Generate the Linux recorder's streamable VP8/Opus intermediate at 5 fps.
    pulse = "between(mod(t,60),2,2.6)"
    video = f"color=black:s=160x90:r=5:d={seconds},drawbox=c=white:t=fill:enable='{pulse}'"
    audio = f"sine=f=800:r=48000:d={seconds},volume=0:enable='not({pulse})'"
    sp.run(["ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i", video,
            "-f", "lavfi", "-i", audio, "-c:v", "libvpx", "-deadline", "realtime",
            "-cpu-used", "8", "-g", "25", "-c:a", "libopus", "-b:a", "32k",
            "-live", "1", path], check=True, timeout=max(300, seconds))


def verify_media(path, seconds):
    probe = json.loads(sp.check_output([
        "ffprobe", "-v", "error", "-show_entries", "stream=codec_type,codec_name,duration",
        "-of", "json", path], timeout=60))
    streams = probe["streams"]
    assert sorted(s["codec_name"] for s in streams) == ["aac", "h264"], streams
    durations = [float(s["duration"]) for s in streams]
    assert all(abs(d - seconds) < 0.25 for d in durations), streams
    assert abs(durations[0] - durations[1]) < 0.1, streams

    # Decode both tracks to completion and compare actual presentation times,
    # not just the container duration. Ignore the final black/silent EOF event.
    run = sp.run(["ffmpeg", "-hide_banner", "-nostdin", "-nostats", "-v", "info",
                  "-xerror", "-i", path, "-map", "0:v:0", "-map", "0:a:0",
                  "-vf", "blackdetect=d=1", "-af", "silencedetect=n=-35dB:d=1",
                  "-f", "null", "-"], stderr=sp.PIPE, text=True, timeout=max(180, seconds))
    assert run.returncode == 0, run.stderr[-1200:]
    expected = list(range(2, seconds, 60))

    def markers(tag):
        times = [float(t) for t in re.findall(tag + r":\s*([0-9.]+)", run.stderr)]
        times = [t for t in times if t < seconds - 1]
        assert len(times) == len(expected), (tag, len(times), len(expected), times[:4])
        assert all(abs(a - b) < 0.1 for a, b in zip(times, expected)), (tag, times)
        return times

    video, audio = markers("black_end"), markers("silence_end")
    skew = [a - v for a, v in zip(audio, video)]
    assert max(map(abs, skew)) < 0.08 and max(skew) - min(skew) < 0.05, skew
    return f"{len(skew)} markers, max A/V skew {max(map(abs, skew))*1000:.1f} ms"


def test(worker, root, seconds):
    env = dict(os.environ, ZVUKOPIS_LIBRARY=str(root), ZVUKOPIS_NO_NETWORK="1",
               TMPDIR=str(root), LC_ALL="C")

    def request(action, *, ok=True, **payload):
        raw = sp.check_output([worker], input=json.dumps(dict(action=action, **payload)).encode(),
                              cwd=root, env=env, timeout=max(300, seconds) if action == "finish" else 60)
        data = json.loads(raw)
        assert data["ok"] == ok, (action, data.get("error"))
        return data.get("value")

    uid = str(uuid.uuid4())
    session = dict(id=uid, source="Экран", title="Sync fixture", project=None,
                   created=time.time(), model="gigaam-v4-e2e-rnnt", language="ru",
                   transcribe=False, diarize=False)
    folder = Path(request("begin", session=session))
    assert folder.resolve() == root / "Captures" / uid
    source = folder / "capture.mkv"
    generate(source, seconds)
    assert request("pending") == [uid]
    record = request("finish", id=uid)
    assert record["id"] == uid and record["status"] == "Готово"
    assert record["media"]["video"] and abs(record["media"]["duration"] - seconds) < 0.25
    path = root / "Media" / uid.upper() / "media.mp4"
    assert path.with_name("wave.bin").stat().st_size > 0
    with path.open("rb") as stream:
        assert hashlib.file_digest(stream, "sha256").hexdigest() == record["media"]["copyDigest"]
    request("ack", id=uid, ok=False)
    assert source.exists() and request("pending") == [uid]
    (root / "Library.json").write_text(json.dumps({"recordings": [record]}), encoding="utf-8")
    assert request("ack", id=uid)
    assert not folder.exists() and not request("pending")
    assert list(root.rglob("*.mp4")) == [path]
    result = verify_media(path, seconds)
    print(f"OK {seconds}s synthetic VP8/Opus → H.264/AAC, {result}, digest, waveform, commit and cleanup")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("worker", type=Path)
    parser.add_argument("--minutes", type=int, default=30, help="Whole minutes (1–240) plus a five-second tail")
    args = parser.parse_args()
    if not 1 <= args.minutes <= 240 or not __debug__:
        parser.error("Use 1–240 minutes and Python with assertions enabled")
    with tempfile.TemporaryDirectory(prefix="zv-sync-") as tmp:
        test(args.worker.resolve(strict=True), Path(tmp).resolve(), args.minutes * 60 + 5)


if __name__ == "__main__":
    main()
