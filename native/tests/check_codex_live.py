#!/usr/bin/env python3
"""Opt-in, single-request check of a signed-in ChatGPT CLI with synthetic text."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess as sp
import tempfile
import uuid


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("worker", type=Path)
    parser.add_argument("--live-synthetic", action="store_true")
    args = parser.parse_args()
    if not __debug__ or not args.live_synthetic or os.getenv("ZVUKOPIS_NO_NETWORK"):
        parser.error("Requires assertions and explicit --live-synthetic with networking enabled.")
    worker = args.worker.resolve(strict=True)
    cli = shutil.which("codex")
    if not cli:
        parser.error("Codex CLI is required.")
    with tempfile.TemporaryDirectory(prefix="zv-synthetic-") as tmp:
        root = Path(tmp).resolve()
        env = {k: os.environ[k] for k in ("HOME", "USERPROFILE", "PATH", "SystemRoot", "TMPDIR",
                                        "TEMP", "TMP", "LocalAppData", "AppData", "CODEX_HOME")
               if k in os.environ}
        env.update(ZVUKOPIS_LIBRARY=str(root), LANG="en_US.UTF-8")
        check = sp.run([cli, "login", "status"], env=env, cwd=root, capture_output=True, timeout=15)
        if check.returncode or b"Logged in using ChatGPT" not in check.stdout + check.stderr:
            parser.error("Needs a ChatGPT session. API-key accounts are excluded.")
        uid, fid = str(uuid.uuid4()), str(uuid.uuid4())
        phrase = "На тесте выбрали бирюзовый цвет для макета."
        question = "Какой цвет выбрали для макета?"
        row = dict(id=uid, title="QA", created=0, source=(root/"test.wav").as_uri(), status="Готово",
                   model="gigaam-v4-e2e-rnnt", language="ru", diarize=False, wantsMinutes=False,
                   transcript=dict(names=[], phrases=[dict(id=fid, start=0, end=1, text=phrase, speaker=0)]))
        index = root / "Library.json"
        index.write_text(json.dumps({"recordings": [row]}), encoding="utf-8")
        before = index.read_bytes()

        def call(action, **request):
            data = json.dumps(dict(action=action, **request)).encode()
            reply = json.loads(sp.check_output([worker], input=data, cwd=root, env=env, timeout=320))
            assert reply["ok"], reply.get("error", "Worker failed")
            return reply["value"]

        request = dict(id=uid, provider="Codex CLI", model="", question=question, masked=True)
        approved = call("preview", **request)
        assert approved["sourceIDs"] == [fid] and len(approved["messages"]) == 1
        body = json.dumps(approved["messages"], ensure_ascii=False)
        assert phrase in body and question in body and fid not in body and str(root) not in body
        reply = call("send", approved=approved, confirmations=1, **request)
        answer = reply["chat"]
        assert index.read_bytes() == before
        assert answer["phraseIDs"] == [fid], "Missing source reference"
        assert "бирюзов" in answer["answer"].lower(), "Unexpected answer"
        print("OK live ChatGPT via Codex CLI, one synthetic request, expected color and phrase ID, index unchanged")


if __name__ == "__main__":
    main()
