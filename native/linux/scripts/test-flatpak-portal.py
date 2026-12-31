#!/usr/bin/env python3
"""Verify GTK FileChooser and Documents portals in a private Flatpak desktop.

Use a disposable user's session with the installed package, Xvfb 1400x880,
Openbox, xdotool, dbus-run-session, xdg-desktop-portal and its GTK backend.
Use --shots DIR with ImageMagick to save screenshots. For the optional
two-stage test, run --hold TAG and then --reopen TAG after a guest reboot.
"""
import argparse
import hashlib
import json
import os
import re
from pathlib import Path
import subprocess as sp
import tempfile
import time
from urllib.parse import unquote, urlparse
import wave


APP = "ru.zvukopis.linux"
RUN = ["flatpak", "run", "--user", "--unshare=network", "--nosocket=pulseaudio"]
SETTINGS = ["--env=ZVUKOPIS_NO_NETWORK=1", "--env=GSK_RENDERER=cairo",
            "--env=GSETTINGS_BACKEND=memory", "--env=GTK_A11Y=none", "--env=GDK_BACKEND=x11"]


def output(*cmd):
    return sp.check_output([str(arg) for arg in cmd], text=True, timeout=20).strip()


def x(*args):
    return output("xdotool", *args)


def stop(proc):
    if proc and proc.poll() is None:
        proc.terminate()
        proc.wait(timeout=8)


def check_visible(path):
    return output(*RUN, "--command=sh", APP, "-c",
                  'if test -r "$1"; then echo readable; else echo denied; fi', "check", path)


def boot_id():
    return Path("/proc/sys/kernel/random/boot_id").read_text().strip()


def verify_source(wav, path):
    actual = output(*RUN, "--command=sha256sum", APP, str(path)).split()[0]
    assert hashlib.sha256(wav.read_bytes()).hexdigest() == actual, "The granted file changed."
    assert check_visible(wav) == "denied", "An unrestricted source path was exposed."
    assert check_visible(wav.with_name("other.wav")) == "denied"
    assert check_visible(path.with_name("other.wav")) == "denied", "Directory access was granted."
    print("OK A new sandbox read the document with matching SHA-256. Its sibling remains inaccessible.")


def revoke(wav, path):
    sp.run(["flatpak", "document-unexport", str(wav)], check=True, timeout=12)
    assert check_visible(path) == "denied", "The temporary grant was not revoked."
    print("OK Revoking the temporary document removed file access.")


def reopen(root, commit):
    assert root.is_dir() and not root.is_symlink()
    grant = json.loads((root / "grant.json").read_bytes())
    assert grant["commit"] == commit
    assert grant["boot"] != boot_id(), "This step requires a new guest boot."
    wav = root / "voice-test.wav"
    assert not wav.is_symlink() and hashlib.sha256(wav.read_bytes()).hexdigest() == grant["digest"]
    assert re.fullmatch("[a-fA-F0-9]+", grant["id"])
    path = Path(os.environ["XDG_RUNTIME_DIR"]) / "doc" / grant["id"] / wav.name
    assert str(path) == grant["path"]
    verify_source(wav, path)
    revoke(wav, path)
    for name in ("voice-test.wav", "other.wav", "grant.json"):
        (root / name).unlink()
    root.rmdir()
    print("OK The selected document survived a guest reboot.")


def exercise(root, library, shots, persist=None):
    wav = root / "voice-test.wav"
    hidden = root / "other.wav"
    with wave.open(str(wav), "wb") as stream:
        stream.setparams((1, 2, 16000, 0, "NONE", ""))
        stream.writeframes(b"\0\0" * 16000)
    hidden.write_bytes(wav.read_bytes())
    kept = False
    index = library / "Library.json"
    index.write_text(json.dumps(dict(recordings=[], projects=[], initialized=True)))
    (library / "Desktop.json").write_text(json.dumps(dict(
        updates=False, usage=False, diagnostics=False, theme=1, english=False)))
    wm = app = None

    def snap(name):
        if shots:
            sp.run(["import", "-window", "root", shots / (name + ".png")], check=True, timeout=10)

    try:
        wm = sp.Popen(["openbox"], stdout=sp.DEVNULL, stderr=sp.DEVNULL)
        time.sleep(1)
        assert check_visible(wav) == "denied", "The source is already readable without a portal."
        app = sp.Popen([*RUN, *SETTINGS, f"--env=ZVUKOPIS_LIBRARY={library}", APP])
        main = x("search", "--sync", "--onlyvisible", "--class", "^zvukopis(-linux)?$").splitlines()[-1]
        x("windowactivate", "--sync", main, "sleep", 1.5, "key", "--clearmodifiers", "ctrl+o")
        time.sleep(2)
        snap("chooser")
        x("key", "--clearmodifiers", "ctrl+l", "sleep", .4, "key", "ctrl+a", "sleep", .2,
          "type", "--delay", 20, wav)
        time.sleep(.5)
        snap("selected")
        x("key", "Return", "sleep", 1.8)
        snap("import")
        x("mousemove", 700, 616, "click", 1, "sleep", .9)
        deadline = time.monotonic() + 6
        while time.monotonic() < deadline and not json.loads(index.read_bytes())["recordings"]:
            time.sleep(.12)
        snap("draft")
        record, = json.loads(index.read_bytes())["recordings"]
        assert record["status"] == "Черновик"
        source = urlparse(record["source"])
        assert source.scheme == "file"
        path = Path(unquote(source.path))
        document = path.relative_to(Path(os.environ["XDG_RUNTIME_DIR"]) / "doc")
        assert len(document.parts) == 2 and path.name == wav.name
        doc_id = document.parts[0]
        grants = output("flatpak", "documents", "--columns=id,origin,permissions", APP)
        assert any(doc_id in row and str(wav) in row and "read" in row for row in grants.splitlines()), grants
        x("windowactivate", "--sync", main, "key", "ctrl+q")
        assert app.wait(timeout=15) == 0
        app = None
        # A second sandbox must be able to reopen exactly the URI in Library.json.
        print("OK GTK chooser granted one document and saved its URI in the draft.")
        verify_source(wav, path)
        if persist:
            grant = dict(id=doc_id, path=str(path), digest=hashlib.sha256(wav.read_bytes()).hexdigest(),
                         boot=boot_id(), commit=persist)
            (root / "grant.json").write_text(json.dumps(grant))
            kept = True
            print("OK Saved the document grant for the next guest boot.")
        else:
            revoke(wav, path)
    except Exception:
        snap("failure")
        raise
    finally:
        stop(app)
        stop(wm)
        if not kept:
            sp.run(["flatpak", "document-unexport", str(wav)], stdout=sp.DEVNULL,
                   stderr=sp.DEVNULL, timeout=10)


def main():
    if (not __debug__ or os.environ.get("ZV_TEST_PRIVATE_DISPLAY") != "1"
            or not os.getenv("DBUS_SESSION_BUS_ADDRESS") or not os.getenv("XDG_RUNTIME_DIR")):
        raise SystemExit("Use a private Xvfb and D-Bus test session.")
    args = argparse.ArgumentParser()
    args.add_argument("--shots", type=Path)
    args.add_argument("--commit")
    stages = args.add_mutually_exclusive_group()
    stages.add_argument("--hold", metavar="TAG", help="Keep the synthetic WAV across a guest reboot.")
    stages.add_argument("--reopen", metavar="TAG", help="Verify and revoke that grant after reboot.")
    options = args.parse_args()
    if options.shots:
        options.shots.mkdir(parents=True, exist_ok=False)
    assert x("getdisplaygeometry") == "1400 880"
    commit = output("flatpak", "info", "--user", "--show-commit", APP)
    if options.commit:
        assert commit == options.commit, "Wrong installed commit."
    print("Testing Flatpak", commit, flush=True)
    tag = options.hold if options.hold is not None else options.reopen
    if tag is not None:
        if not re.fullmatch("[a-z0-9-]{1,32}", tag):
            args.error("Use a short lowercase test tag.")
        root = Path.home() / ("portal-qa-" + tag)
        if options.reopen:
            reopen(root, commit)
            return
    data = Path.home() / ".var/app" / APP / "data"
    data.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="qa-library-", dir=data) as library:
        if options.hold:
            root.mkdir(mode=0o700)
            exercise(root, Path(library), options.shots, persist=commit)
        else:
            with tempfile.TemporaryDirectory(prefix="portal-", dir=Path.home()) as files:
                exercise(Path(files), Path(library), options.shots)


if __name__ == "__main__":
    main()
