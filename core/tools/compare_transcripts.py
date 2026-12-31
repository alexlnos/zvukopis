#!/usr/bin/env python3
"""Compare public-fixture transcripts from macOS and the Rust ASR example.

No transcript text, meeting names or paths are printed in the comparison report.
"""
import argparse
import json
from pathlib import Path

WORD_TOLERANCE_SECONDS = 0.041


def load_rust_example(path: Path):
    lines = [line for line in path.read_text(encoding="utf-8").splitlines() if line.strip()]
    if not lines:
        raise ValueError("empty Rust example output")
    return json.loads(lines[-1])


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("macos", type=Path, help="JSON written by ZV_TEST_TRANSCRIPT")
    parser.add_argument("rust", type=Path, help="stdout of the recognize example")
    args = parser.parse_args()
    mac = json.loads(args.macos.read_text(encoding="utf-8"))["phrases"]
    rust = load_rust_example(args.rust)["phrases"]
    if len(mac) != len(rust):
        raise SystemExit(f"phrase count differs: macOS={len(mac)}, Rust={len(rust)}")
    differences = []
    total_words = 0
    for index, (expected, actual) in enumerate(zip(mac, rust), 1):
        if expected["text"] != actual["text"]:
            raise SystemExit(f"text differs at phrase {index}")
        if (expected["start"], expected["end"]) != (actual["start"], actual["end"]):
            raise SystemExit(f"bounds differ at phrase {index}")
        expected_starts = expected.get("wordStarts", [])
        actual_starts = actual.get("wordStarts", [])
        if len(expected_starts) != len(actual_starts):
            raise SystemExit(f"word count differs at phrase {index}")
        total_words += len(expected_starts)
        for word, (left, right) in enumerate(zip(expected_starts, actual_starts), 1):
            delta = abs(left - right)
            if delta > WORD_TOLERANCE_SECONDS:
                raise SystemExit(f"word start differs by {delta:.6f}s at phrase {index}, word {word}")
            if delta:
                differences.append(delta)
    maximum = max(differences, default=0.0)
    print(
        f"OK: {len(mac)} phrases, identical text and bounds; "
        f"{total_words} word starts checked; {len(differences)} within tolerance; "
        f"max delta {maximum:.3f}s"
    )


if __name__ == "__main__":
    main()
