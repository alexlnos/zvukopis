"""Make an isolated local two-voice control for the macOS speaker tests."""

import json
import subprocess
import tempfile
import wave
from pathlib import Path


lines = [
    ("Milena", "Обсудим план на неделю. Я предлагаю провести встречу во вторник в десять утра."),
    ("Daniel", "Tuesday works for me. I will bring the presentation and the notes from our last meeting."),
    ("Milena", "Отлично. Тогда я забронирую большую переговорную комнату на втором этаже."),
    ("Daniel", "Thank you. Please invite the whole team so that everyone can ask questions."),
    ("Milena", "Хорошо. Отправлю приглашение сегодня после обеда."),
    ("Daniel", "Perfect. See you on Tuesday morning. Have a good day."),
]

root = Path(__file__).resolve().parents[1] / ".build" / "speaker-fixture"
root.mkdir(parents=True, exist_ok=True)
spans = []
with tempfile.TemporaryDirectory(dir=root) as work, wave.open(str(root / "dialogue.wav"), "wb") as out:
    out.setparams((1, 2, 16000, 0, "NONE", "not compressed"))
    for index, (voice, text) in enumerate(lines):
        clip = Path(work) / f"{index}.aiff"
        subprocess.run(["say", "-v", voice, "-o", str(clip), text], check=True)
        data = subprocess.check_output(
            ["ffmpeg", "-v", "error", "-i", str(clip), "-f", "s16le", "-ar", "16000", "-ac", "1", "-"]
        )
        start = out.tell() / 16000
        out.writeframes(data)
        spans.append([start, out.tell() / 16000])
        out.writeframes(bytes(3200))
(root / "dialogue-intervals.json").write_text(json.dumps(spans))
