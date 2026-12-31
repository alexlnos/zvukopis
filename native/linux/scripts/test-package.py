#!/usr/bin/env python3
"""Launch a trusted, locally built .deb and AppImage on a private X display."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess as sp
import tempfile
import time


def launch(binary, home):
    env = dict(os.environ, HOME=str(home), XDG_CONFIG_HOME=str(home / "config"),
               XDG_CACHE_HOME=str(home / "cache"), XDG_DATA_HOME=str(home / "data"),
               ZVUKOPIS_LIBRARY=str(home / "Library"), ZVUKOPIS_NO_NETWORK="1",
               LC_ALL="C.UTF-8", GSETTINGS_BACKEND="memory", GSK_RENDERER="cairo",
               GTK_A11Y="none", APPIMAGE_EXTRACT_AND_RUN="1")
    for key in ["ZVUKOPIS_RESOURCES", "LD_LIBRARY_PATH", "PYTHONPATH", "GST_PLUGIN_PATH"]:
        env.pop(key, None)
    wm = sp.Popen(["openbox"], env=env, stdout=sp.DEVNULL, stderr=sp.DEVNULL)
    try:
        proc = sp.Popen([binary], cwd=home, env=env, stdout=sp.DEVNULL, stderr=sp.PIPE)
        try:
            # The Debian launcher is a symlink named zvukopis, whereas the
            # AppImage entry point passes the full executable name as argv[0].
            win = sp.check_output(["xdotool","search","--sync","--onlyvisible","--class","^zvukopis(-linux)?$"],
                                  timeout=45,env=env,text=True).splitlines()[-1]
            sp.run(["xdotool","windowactivate","--sync",win],check=True,env=env,timeout=12)
            time.sleep(1)
            assert (home / "Library/Models").is_dir()
            sp.run(["xdotool","key","--clearmodifiers","alt+F4"],check=True,env=env,timeout=8)
            _, errors = proc.communicate(timeout=25)
            assert proc.returncode == 0 and not any(tag in errors for tag in
                [b"CRITICAL",b"panicked",b"error while loading shared libraries"]), "launch or shutdown failed"
            print("OK fresh library, native window, normal exit:", binary.name, flush=True)
        finally:
            if proc.poll() is None:
                proc.terminate()
                proc.wait(timeout=10)
    finally:
        wm.terminate()
        wm.wait(timeout=10)


def check_flatpak(bundle, stage):
    repo = stage / "verify-ostree"
    tool = ["ostree", "--repo=" + str(repo)]
    sp.run([*tool,"init","--mode=archive-z2"],check=True)
    sp.run(["flatpak","build-import-bundle",repo,bundle],check=True,timeout=300)
    ref = "app/ru.zvukopis.linux/x86_64/stable"
    sp.run([*tool,"fsck","--quiet"],check=True,timeout=180)
    for file in ["files/AppRun","files/bin/zvukopis","files/usr/bin/zvukopis-linux",
                 "files/usr/lib/pixbuf.cache","files/usr/lib/libpixbufloader-svg.so",
                 "files/usr/bin/zvuk-worker","files/usr/bin/ffmpeg","files/usr/bin/ffprobe",
                 "files/usr/bin/parec","files/usr/bin/pactl",
                 "files/usr/bin/capture.py","files/usr/bin/capture_guard.py",
                 "files/usr/bin/recording_panel.py","files/usr/bin/recording_tray.py",
                 "export/share/applications/ru.zvukopis.linux.desktop"]:
        sp.run([*tool,"ls",ref,"/"+file],check=True,stdout=sp.DEVNULL)
    print("OK Flatpak import, OSTree integrity, launcher and payload")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("packages", type=Path)
    opts = parser.parse_args()
    if os.environ.get("ZV_TEST_PRIVATE_DISPLAY") != "1" or not os.environ.get("DBUS_SESSION_BUS_ADDRESS"):
        parser.error("Use xvfb-run, dbus-run-session and ZV_TEST_PRIVATE_DISPLAY=1")
    root = opts.packages.resolve()
    deb, = root.glob("Zvukopis-*-linux-deb-x64.deb")
    image, = root.glob("Zvukopis-*-linux-appimage-x64.AppImage")
    with tempfile.TemporaryDirectory(prefix="zv-stage-") as tmp:
        stage = Path(tmp)
        for bundle in root.glob("Zvukopis-*-linux-x64.flatpak"):
            if not shutil.which("ostree") or not shutil.which("flatpak"):
                parser.error("Install the ostree and flatpak CLI tools to validate a Flatpak bundle")
            check_flatpak(bundle,stage)
        sp.run(["dpkg-deb","-x",deb,stage / "deb"],check=True)
        sp.run([image,"--appimage-extract"],cwd=stage,stdout=sp.DEVNULL,check=True,timeout=100)
        for name, prefix, binary in [
                ("deb",stage / "deb/usr/lib/zvukopis",stage / "deb/usr/bin/zvukopis"),
                ("image",stage / "squashfs-root/usr/bin",image)]:
            home = stage / ("home-" + name)
            home.mkdir()
            for file in ["zvuk-worker","zvukopis-linux","capture.py","capture_guard.py",
                         "recording_panel.py","recording_tray.py","en.json",
                         "Resources/AppIcon.png","Resources/Cover-0.jpg","Resources/Cover-1.jpg","Resources/Cover-2.jpg"]:
                assert (prefix/file).stat().st_size > 0, file
            if name == "image":
                for tool in ("parec", "pactl", "gdk-pixbuf-query-loaders"):
                    assert os.access(prefix / tool, os.X_OK), tool
                assert (prefix.parent / "lib/libpixbufloader-svg.so").stat().st_size > 0
            else:
                dependencies = sp.check_output(["dpkg-deb","-f",deb,"Depends"],text=True)
                for dependency in ("pulseaudio-utils", "librsvg2-common", "adwaita-icon-theme"):
                    assert dependency in dependencies, dependency
            env = dict(os.environ, ZVUKOPIS_LIBRARY=str(home/"Library"), ZVUKOPIS_NO_NETWORK="1")
            data = json.loads(sp.check_output([prefix/"zvuk-worker"], env=env, input=b'{"action":"preferences"}'))
            assert data["ok"] and data["value"]["usage"] and data["value"]["diagnostics"]
            launch(binary, home)


if __name__ == "__main__":
    main()
