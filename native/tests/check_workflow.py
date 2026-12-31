#!/usr/bin/env python3
"""Read-only checks for isolated MP3/MP4 first-run libraries and exports."""

import argparse
import hashlib
import json
from pathlib import Path
import uuid


def check(condition, stage):
    if not condition:
        raise AssertionError(stage)


def load(index):
    library = json.loads(index.read_bytes())
    check(library["selectedModel"] == "gigaam-v4-e2e-rnnt", "persisted model")
    project, = library["projects"]
    check(project["name"] == "Студия", "project creation / duplicate rejection")
    records = library["recordings"]
    check(len(records) == len({uuid.UUID(r["id"]) for r in records}) == 3, "three distinct IDs")
    by_title = {r["title"]: r for r in records}
    edited, video, retry = (by_title[k] for k in ("Совещание команды", "Видеовстреча", "Проба"))
    for row in records:
        check(row["status"] == "Готово" and not row.get("failure"), "queue drained")
        check(row["model"] == library["selectedModel"], "model on import")
        check(bool(row.get("favorite")) == (row is edited), "favorite")
        check(row.get("projectID") == (None if row is retry else project["id"]), "project filter")
        digest = ("58016a120dab7d9ab6650a09a52cf58bd1f45ab0ff0d7d1ddacd7e46574c3424"
                  if row is video else "07ae220532fd125861bfade2c493647bfb8ef76f9434389f42afd042ae431c5c")
        media = row["media"]
        check(media["originalDigest"] == media["copyDigest"] == digest, "fixture integrity")
        check(media["video"] == (row is video), "media type")
        # FFprobe 6.1 reports the MP3 container length including encoder
        # padding. Newer builds report the decoded duration instead.
        durations = {15000} if row is video else {38279, 38322}
        check(round(media["duration"] * 1000) in durations, "fixture duration")
        phrases = row["transcript"]["phrases"]
        check(len(phrases) == (5 if row is video else 11), "phrase count")
        end = 0
        for phrase in phrases:
            check(end <= phrase["start"] < phrase["end"] <= media["duration"] + 0.05,
                  "ordered non-overlapping phrases")
            end = phrase["end"]
    before = retry["transcript"]["phrases"]
    control = "\n".join(p["text"] for p in before).encode()
    check(hashlib.sha256(control).hexdigest() ==
          "5bd0a571316bf46fa9ac28137bb583410b7e5ade5a3d2f8ac404a8e3e63bc5a0", "recovered MP3")
    check(sum(len(p["wordStarts"]) for p in before) == 79, "original word timing")
    after = edited["transcript"]["phrases"]
    check(edited["transcript"]["names"] == ["Марина"], "speaker after redo")
    check(after[0]["text"] == "Когда покажем макеты клиенту?" and not after[0].get("wordStarts"),
          "text edit invalidates stale timing")
    for a, b in zip(before[1:], after[1:]):
        check(a["text"] == b["text"] and a["wordStarts"] == b["wordStarts"], "unmodified lines")
    return by_title


def timecode(ms, sep):
    seconds, remainder = divmod(ms, 1000)
    return f"00:{seconds // 60:02}:{seconds % 60:02}{sep}{remainder:03}"


def exports(edited, folder):
    def read(ext):
        return (folder / f"Итоги.{ext}").read_bytes().decode("utf-8")

    data = json.loads(read("json"))
    check(data["language"] == "ru" and data["model"] == "GigaAM v4" and data["version"] == 1,
          "JSON metadata")
    check(data["duration_ms"] == round(edited["media"]["duration"] * 1000), "JSON duration")
    check(len(data["segments"]) == 11, "JSON segment count")
    srt, vtt = [], []
    for i, phrase in enumerate(edited["transcript"]["phrases"]):
        start, end = (round(phrase[key] * 1000) for key in ("start", "end"))
        text = phrase["text"]
        check(data["segments"][i] == dict(i=i, speaker="S1", speaker_name="Марина",
                                          start_ms=start, end_ms=end, text=text), "JSON segment")
        cue = f"{timecode(start, '.')} --> {timecode(end, '.')}"
        vtt.append(f"{cue}\nМарина: {text}")
        srt.append(f"{i + 1}\n{cue.replace('.', ',')}\nМарина: {text}")
    check(read("srt") == "\n\n".join(srt) + "\n", "SRT contents")
    check(read("vtt") == "WEBVTT\n\n" + "\n\n".join(vtt) + "\n", "WebVTT contents")
    check(hashlib.sha256(read("txt").encode()).hexdigest() ==
          "198d808bf4edad3321d7e567748d15fb193fab57e8214383de3c8f8832d90b62", "edited TXT")


def compare(first, second):
    for title, record in first.items():
        left = record["transcript"]["phrases"]
        right = second[title]["transcript"]["phrases"]
        for a, b in zip(left, right, strict=True):
            check(a["text"] == b["text"], "cross-platform phrase text")
            check(all(abs(a[k] - b[k]) <= .020001 for k in ("start", "end")), "boundary delta")
            words = zip(a.get("wordStarts") or [], b.get("wordStarts") or [], strict=True)
            check(all(abs(x - y) <= .040001 for x, y in words), "word delta")


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("index", type=Path)
    parser.add_argument("exports", type=Path)
    parser.add_argument("--compare", nargs=2, type=Path, metavar=("SECOND_INDEX", "SECOND_EXPORTS"))
    args = parser.parse_args()
    records = load(args.index)
    exports(records["Совещание команды"], args.exports)
    print("OK: model, project, favorite, retry, 27 phrases, edits, TXT/SRT/WebVTT/JSON")
    if args.compare:
        other = load(args.compare[0])
        exports(other["Совещание команды"], args.compare[1])
        compare(records, other)
        print("OK: both libraries and exports, matching text, bounds <=20 ms, words <=40 ms")


if __name__ == "__main__":
    main()
