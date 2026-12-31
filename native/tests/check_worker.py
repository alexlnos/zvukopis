#!/usr/bin/env python3
"""Black-box desktop worker checks. All mutations stay in temporary libraries."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import uuid


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("worker", type=Path)
    parser.add_argument("--speakers", type=Path, help="Isolated two-voice test library, including Models")
    args = parser.parse_args()
    worker = args.worker.resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="zv-worker-") as folder:
        root = Path(folder)
        env = dict(os.environ, ZVUKOPIS_LIBRARY=folder, ZVUKOPIS_NO_NETWORK="1")

        def run(action, expected=True, **values):
            reply = subprocess.run([worker], input=json.dumps({"action": action, **values}).encode(),
                                   capture_output=True, check=True, timeout=300, env=env)
            result = json.loads(reply.stdout)
            assert result["ok"] is expected, action
            assert b"private-test-string" not in reply.stderr
            return result.get("value")

        settings = run("preferences")
        assert settings["usage"] and settings["diagnostics"]
        for usage, diagnostics in [(False, True), (True, False), (False, False)]:
            settings.update(usage=usage, diagnostics=diagnostics, english=True, theme=2)
            assert run("configure", settings=settings)
            assert run("preferences") == settings
        run("configure", False, settings={"theme": 3})
        assert run("preferences") == settings
        run("install_update", False, confirmed=False)
        run("update", False, automatic=False)
        run("enroll", False, confirmed=False, name="private-test-string")
        assert run("profiles") == []
        print("OK preferences, update guard, voice consent")
        doc = json.loads((Path(__file__).resolve().parents[2] / "core/fixtures/library-v1.json").read_bytes())
        row = next(r for r in doc["recordings"] if r["transcript"]["phrases"])
        # Use the host's file-URL syntax, even when the fixture was written on macOS.
        row["source"] = (root/"sample.mp3").as_uri()
        row["title"] = "private-test-string"
        row["chat"] = []
        doc["recordings"] = [row]
        index = root / "Library.json"
        index.write_bytes(json.dumps(doc).encode())
        for provider in ["OpenAI API","Anthropic API","Codex CLI","Claude Code"]:
            request = dict(id=row["id"], provider=provider, model="test", question="Why?", masked=True)
            preview = run("preview", **request)
            assert "private-test-string" not in json.dumps(preview)
            assert all("Why?" in m for m in preview["messages"])
            run("send", False, **request, approved=preview, confirmations=0)
            run("send", False, **request, approved=preview, confirmations=len(preview["messages"]))
        print("OK four assistant previews and offline refusal")
        if not args.speakers:
            return
        fixture = args.speakers
        pair = next(r for r in json.loads((fixture/"Library.json").read_bytes())["recordings"]
                    if uuid.UUID(r["id"]) == uuid.UUID("92c35ff0-9046-47d2-895c-8503fc21dcaf"))
        pair["source"] = (root/"two-voices.mp3").as_uri()
        doc["recordings"] = [pair]
        index.write_bytes(json.dumps(doc).encode())
        directory = str(uuid.UUID(pair["id"])).upper()
        shutil.copytree(fixture / "Media" / directory, root / "Media" / directory)
        for sub in (fixture/"Models").glob("speakrs-*"):
            shutil.copytree(sub,root/"Models"/sub.name)
        for count in (1,2,6):
            result = run("import_voices",record={**pair,"speakerCount":count})
            assert len(set(p["speaker"] for p in result["phrases"])) == min(count,2)
        print("OK real inference on two-voice fixture with caps 1, 2 and 6")


if __name__ == "__main__":
    main()
