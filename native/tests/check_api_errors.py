#!/usr/bin/env python3
"""Optional live auth rejection and forced disconnection, using only fixed QA data."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import tempfile
import uuid


def test(worker, root, live):
    # Never copy API keys, CLI state, user records or user-supplied text.
    env = dict(HOME=str(root), PATH="/usr/bin:/bin", ZVUKOPIS_LIBRARY=str(root))
    if os.name == "nt":
        env["SystemRoot"] = os.environ["SystemRoot"]
    uid = str(uuid.uuid4())
    recording = dict(id=uid, source=(root/"test.mp3").as_uri(), title="QA", created=0,
                     status="Готово", model="gigaam-v4-e2e-rnnt", language="ru",
                     diarize=False, wantsMinutes=False, transcript=dict(names=[], phrases=[
                         dict(id=str(uuid.uuid4()), start=0, end=1, text="Test.", speaker=0)]))
    index = root / "Library.json"
    index.write_text(json.dumps({"recordings":[recording]}), encoding="utf-8")
    before = index.read_bytes()

    def call(action, **fields):
        raw = subprocess.check_output([worker], input=json.dumps(dict(action=action, **fields)).encode(),
                                      env=env, timeout=35, cwd=root)
        return json.loads(raw)

    for provider, model in (("OpenAI API", "gpt-5-mini"), ("Anthropic API", "claude-sonnet-5-5")):
        request = dict(id=uid,provider=provider,model=model,question="Test?",masked=True)
        preview = call("preview",**request)
        assert preview["ok"], preview.get("error")
        details = preview["value"]
        request.update(approved=details,confirmations=len(details["messages"]),key="invalid-qa-placeholder")
        for connected in ([False,True] if live else [False]):
            if connected:
                env.pop("HTTPS_PROXY", None)
            else:
                env["HTTPS_PROXY"]="http://127.0.0.1:1"
            result = call("send", **request)
            assert not result["ok"] and index.read_bytes() == before
            reason = result.get("error", "")
            print(provider, "online" if connected else "disconnected", reason, flush=True)
            assert ("Ключ API" if connected else "Нет связи") in reason, reason


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("worker", type=Path)
    parser.add_argument("--live-rejection", action="store_true",
                        help="Contact both provider APIs with a deliberately invalid placeholder")
    args = parser.parse_args()
    if not __debug__ or args.live_rejection and "ZVUKOPIS_NO_NETWORK" in os.environ:
        parser.error("Assertions must be enabled. Live checks require networking.")
    with tempfile.TemporaryDirectory(prefix="zv-provider-qa-") as folder:
        test(args.worker.resolve(strict=True), Path(folder), args.live_rejection)
