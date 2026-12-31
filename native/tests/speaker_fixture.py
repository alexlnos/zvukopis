#!/usr/bin/env python3
"""Create a new isolated six-turn demo on macOS or verify it after analysis."""
import argparse
from array import array
import hashlib
import json
from pathlib import Path
import subprocess
import tempfile
import time
import uuid


RECORD = "92c35ff0-9046-47d2-895c-8503fc21dcaf"
TURNS = [
    ("Milena", "На сегодняшней встрече обсудим новый проект и сроки запуска. Когда будет готова первая версия?"),
    ("Daniel", "We can send the first version to the client next Wednesday. Testing will take another three days."),
    ("Milena", "Хорошо. Тогда покажем макеты во вторник, а в пятницу отправим итоговый отчёт."),
    ("Daniel", "I will check the numbers and prepare the slides. We should leave enough time for questions."),
    ("Milena", "Спасибо. Я добавлю в календарь следующую встречу и приглашу всю команду."),
    ("Daniel", "That sounds good. I will send the agenda and the final list of participants tomorrow morning."),
]


def prepare(root):
    root.mkdir(mode=0o700, exist_ok=False)
    folder = root / "Media" / RECORD.upper()
    folder.mkdir(parents=True)
    pcm = bytearray()
    phrases = []
    with tempfile.TemporaryDirectory() as temp:
        for i, (voice, text) in enumerate(TURNS):
            file = Path(temp) / f"{i}.aiff"
            subprocess.run(["say", "-v", voice, "-r", "157", "-o", file, text], check=True)
            start = len(pcm) / 32000
            pcm.extend(subprocess.check_output(["ffmpeg", "-v", "error", "-i", file,
                                                "-ar", "16000", "-ac", "1", "-f", "s16le", "-"]))
            phrases.append(dict(id=str(uuid.uuid4()), start=start, end=len(pcm) / 32000,
                                speaker=0, text=text))
            pcm.extend(bytes(16000))  # half a second of silence
    path = folder / "media.mp3"
    subprocess.run(["ffmpeg", "-v", "error", "-ar", "16000", "-f", "s16le", "-ac", "1",
                    "-i", "-", "-b:a", "64k", path], input=pcm, check=True)
    samples = array("h", pcm)
    peaks = bytes(round((max(map(abs, samples[i:i + 320])) / 32768) ** .5 * 255)
                  for i in range(0, len(samples), 320))
    (folder / "wave.bin").write_bytes(peaks)
    digest = hashlib.sha256(path.read_bytes()).hexdigest()
    stat = path.stat()
    identity = dict(volume=stat.st_dev, inode=stat.st_ino, size=stat.st_size,
                    modified=stat.st_mtime - 978307200)
    media = dict(filename=path.name, video=False, duration=len(pcm) / 32000, compressed=False,
                 extraTracks=False, original=identity, copy=identity, originalDigest=digest, copyDigest=digest)
    record = dict(id=RECORD, title="Планирование запуска", created=time.time() - 978307200,
                  source=path.as_uri(), model="gigaam-v4-e2e-rnnt", language="ru",
                  diarize=False, wantsMinutes=False, status="Готово", media=media,
                  transcript=dict(phrases=phrases, names=[]))
    (root / "Library.json").write_text(json.dumps(dict(recordings=[record], initialized=True)),
                                       encoding="utf-8")


def verify(root):
    lib = json.loads((root / "Library.json").read_bytes())
    record = next(r for r in lib["recordings"] if r["id"].lower() == RECORD)
    transcript = record["transcript"]
    phrases = transcript["phrases"]
    if not record["diarize"] or len(transcript["names"]) != 2:
        raise AssertionError("expected two assigned voices")
    if [p["speaker"] for p in phrases] != [0, 1, 0, 1, 0, 1]:
        raise AssertionError("incorrect speaker order")
    if [p["text"] for p in phrases] != [text for _, text in TURNS]:
        raise AssertionError("analysis changed the text")
    print("OK: 6/6 alternating synthetic turns, original text intact")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", choices=["prepare", "verify"])
    parser.add_argument("library", type=Path)
    args = parser.parse_args()
    (prepare if args.action == "prepare" else verify)(args.library.resolve())
