#!/usr/bin/env python3
"""Black-box worker tests with isolated CLI stand-ins and no real credentials."""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import tempfile
import time

FAKE = r'''
import json, os, pathlib, sys, time
root = pathlib.Path(os.environ["HOME"])
assert root == pathlib.Path(os.environ["ZVUKOPIS_LIBRARY"])
name = pathlib.Path(sys.argv[0]).name
args = sys.argv[1:]
if args == ["login", "status"]:
    sys.exit(0 if (root / "logged").exists() else 1)
if args == ["login"]:
    if os.getenv("DELAY"):
        (root / "waiting").touch()
        time.sleep(10)
    (root / "logged").touch()
    sys.exit(0)
if args[:2] == ["debug", "models"]:
    slug = "offline" if "--bundled" in args else "qa"
    print(json.dumps({"models":[{"slug":slug,"visibility":"list","display_name":"QA","supported_reasoning_levels":[{"effort":"high"}]}]}))
    sys.exit(0)
prompt = sys.stdin.read()
assert "private-fixture" in prompt
assert all("private-fixture" not in a and "fake-secret" not in a for a in args)
if os.getenv("FAIL"):
    print("private-fixture: " + os.environ["FAIL"], file=sys.stderr)
    sys.exit(2)
if "private-question" in prompt:
    if os.getenv("UNSUPPORTED"):
        answer = json.dumps({"answer":"Unsupported answer", "sources":[]})
    elif os.getenv("EMPTY") and len(prompt) < 30000:
        answer = json.dumps({"answer":"", "sources":[]})
    else:
        answer = json.dumps({"answer":"QA", "sources":[1,1]})
else:
    assert "explanation" in prompt
    answer = json.dumps({"summary":"QA",
                         "decisions":[{"text":"Approved", "explanation":"vote", "sources":[1]}],
                         "tasks":[{"what":"Call", "who":"QA", "when":"", "explanation":"agreement", "sources":[1]}]})
if name == "codex":
    assert args[0]=="exec" and "--json" in args and args[-1]=="-"
    assert 'model_reasoning_effort="high"' in args
    assert 'show_raw_agent_reasoning=false' in args
    assert args[args.index("--model")+1]=="qa"
    for kind, text in [("command_execution","private-fixture"),("reasoning","public result"),("agent_message",answer)]:
        print(json.dumps({"type":"item.completed","item":{"type":kind,"text":text}}),flush=True)
else:
    assert name == "claude" and "--bare" in args and "--no-session-persistence" in args
    assert args[args.index("--effort")+1]=="high"
    assert os.environ["ANTHROPIC_API_KEY"]=="fake-secret"
    print(answer)
'''


def main():
    if os.name != "posix" or len(sys.argv) != 2:
        raise SystemExit("usage on Linux or macOS: check_assistant.py /path/to/zvuk-worker")
    worker = Path(sys.argv[1]).resolve(strict=True)
    with tempfile.TemporaryDirectory(prefix="zv-assistant-") as tmp:
        root = Path(tmp).resolve()
        for cli in ("codex", "claude"):
            path = root / cli
            path.write_text("#!" + sys.executable + " -I\n" + FAKE)
            path.chmod(0o700)
        fixture = Path(__file__).resolve().parents[2] / "core/fixtures/library-v1.json"
        doc = json.loads(fixture.read_bytes())
        row = next(r for r in doc["recordings"] if r["transcript"]["phrases"])
        row["source"] = (root / "fixture.mp3").as_uri()
        row["transcript"]["phrases"] = row["transcript"]["phrases"][:1]
        for phrase in row["transcript"]["phrases"]:
            phrase["text"] = "private-fixture " * 4900
        row["chat"] = []
        doc["recordings"] = [row]
        (root / "Library.json").write_text(json.dumps(doc))
        env = {"PATH": str(root), "HOME": str(root), "ZVUKOPIS_LIBRARY": str(root), "TMPDIR": str(root)}

        def run(action, expected=True, extra_env=None, **options):
            p = subprocess.run([worker], input=json.dumps({"action": action, **options}).encode(),
                               capture_output=True, cwd=root, env={**env, **(extra_env or {})},
                               timeout=12, check=True)
            assert p.stderr == b"", "stderr must not expose any data"
            rows = [json.loads(line) for line in p.stdout.splitlines()]
            reply = rows.pop()
            assert reply["ok"] == expected, (action, reply.get("error"))
            if not expected:
                assert "private-fixture" not in reply["error"]
                assert "fake-secret" not in reply["error"]
            return reply.get("value", reply.get("error")), [r["progress"] for r in rows]

        assert not run("codex_status")[0]["signedIn"]
        assert run("codex_models")[0]["models"][0]["id"] == "offline"
        run("codex_models", False, refresh=True)
        run("codex_login", False)
        run("codex_login", False, {"ZVUKOPIS_NO_NETWORK": "1"}, confirmed=True)
        signin = subprocess.Popen([worker], stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                  env={**env, "DELAY": "1"}, cwd=root, start_new_session=True)
        try:
            signin.stdin.write(b'{"action":"codex_login","confirmed":true}')
            signin.stdin.close()
            for _ in range(200):
                if (root / "waiting").exists():
                    break
                time.sleep(0.02)
            assert (root / "waiting").exists()
        finally:
            if signin.poll() is None:
                os.killpg(signin.pid, signal.SIGKILL)
            signin.wait(timeout=3)
        assert not run("codex_status")[0]["signedIn"]
        assert run("codex_login", confirmed=True)[0]["signedIn"]
        assert run("codex_models", refresh=True, confirmed=True)[0]["models"][0]["id"] == "qa"
        print("OK isolated login, cancel, status and model catalogs")

        for provider, model in (("Codex CLI", "qa"), ("Claude Code", "sonnet")):
            current = dict(provider=provider, model=model, effort="high")
            run("assistant_configure", **current, key="fake-secret", question="private-fixture")
            restored = run("assistant_preferences")[0]
            assert restored["provider"] == provider
            if provider == "Codex CLI":
                option = next(o for o in restored["options"] if o["provider"] == provider)
                selected = next(m for m in option["models"] if m["id"] == model)
                assert selected["levels"] == ["high"] and option["effort"] == "high"
                for unsupported in ("low", "ultra"):
                    bad = {**current, "effort": unsupported}
                    run("assistant_configure", False, **bad)
                    run("preview", False, id=row["id"], **bad)
            for question in ("private-question", ""):
                request = dict(**current, id=row["id"], question=question, masked=True)
                preview = run("preview", **request)[0]
                count = len(preview["messages"])
                assert preview["effort"] == "high" and count > 1
                source_id = row["transcript"]["phrases"][0]["id"].lower()
                assert preview["sourceIDs"] == [source_id]
                assert source_id not in json.dumps(preview["messages"])
                request.update(approved=preview, confirmations=count, key="fake-secret", progress=True)
                stale = {**preview, "sourceIDs": ["00000000-0000-0000-0000-000000000000"]}
                run("send", False, **{**request, "approved": stale})
                run("send", False, **{**request, "effort": "low"})
                run("send", False, **{**request, "confirmations": count-1})
                reply, progress = run("send", **request)
                assert progress[0]["part"] == 1 and progress[-1]["part"] == count
                assert all(p["total"] == count for p in progress)
                assert "private-fixture" not in json.dumps(progress)
                if provider == "Codex CLI":
                    assert any(p["summary"] == "public result" for p in progress)
                key = "chat" if question else "minutes"
                assert reply[key]["settings"]["effort"] == "high"
                assert "public result" not in json.dumps(reply)
                if question:
                    assert reply[key]["answer"] == "QA"
                    assert reply[key]["phraseIDs"] == [source_id]
                    partial = run("send", extra_env={"EMPTY":"1"}, **request)[0]["chat"]
                    assert partial["answer"] == "QA" and partial["phraseIDs"] == [source_id]
                    empty = run("send", extra_env={"UNSUPPORTED":"1"}, **request)[0]["chat"]
                    assert empty["answer"] == "Не нашёл подтверждения в расшифровке. Попробуйте уточнить вопрос."
                    assert empty["phraseIDs"] == []
                else:
                    minutes = reply[key]
                    assert minutes["decisions"] == ["Approved"] and len(minutes["tasks"]) == 1
                    assert [n["explanation"] for n in minutes["notes"]] == ["vote", "agreement"]
                    assert all(n["phraseIDs"] == [source_id] and n["index"] == 0 for n in minutes["notes"])
            for code, text in [("unauthorized", "вход" if provider=="Codex CLI" else "Ключ API"),
                               ("rate limit", "лимит"), ("offline", "Нет связи")]:
                err = run("send", False, {"FAIL": code}, **request)[0]
                assert text in err and f"1/{count}" in err, err
        prefs = (root / "Assistant.json").read_text()
        assert all(x not in prefs for x in ("private-fixture", "fake-secret", "public result"))
        print("OK persisted levels, consent bound to source IDs, unsupported and duplicate answers")
        print("OK public progress, unique minutes, source explanations, errors")


if __name__ == "__main__":
    main()
