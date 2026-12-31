#!/usr/bin/env python3
"""Package a locked x86-64 release on Ubuntu 24.04. No root, release keys or publishing."""
import argparse
import hashlib
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess as sp
import tempfile
import tomllib

BASE = Path(__file__).resolve().parents[1]
ROOT = BASE.parents[1]
RESOURCES = ROOT / "Resources"
VERSION = tomllib.loads((BASE / "zvukopis/Cargo.toml").read_text())["package"]["version"]
APP = "ru.zvukopis.linux"
LIB = Path("/usr/lib/x86_64-linux-gnu")
RUNTIME_SHA256 = "617aa77314d57c8b8e4fae9c3f0b35af7b30d5529cb69e98f64f92510ed98a46"
DEPENDS = """libgtk-4-1 (>= 4.14), libgtk-4-media-gstreamer, libadwaita-1-0 (>= 1.5),
 libglib2.0-0t64, libstdc++6, libgcc-s1, libc6 (>= 2.39), ffmpeg, curl, ca-certificates,
 libsecret-tools, pulseaudio-utils, librsvg2-common, adwaita-icon-theme,
 python3, python3-gi, python3-dbus, gir1.2-adw-1, gir1.2-gtk-4.0,
 gir1.2-gstreamer-1.0, gstreamer1.0-libav, gstreamer1.0-plugins-base,
 gstreamer1.0-plugins-good, gstreamer1.0-pipewire, xdg-desktop-portal"""


def copy(src, dest):
    dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copyfile(src, dest)
    dest.chmod(0o755 if os.access(src, os.X_OK) else 0o644)


def tree(src, dest):
    shutil.copytree(src, dest, dirs_exist_ok=True, ignore=shutil.ignore_patterns("__pycache__", "*.pyc", "test", "tests", "*.o", "*.a","config-3.*-linux-gnu"))


def populate(folder, binaries):
    for name in ["zvukopis-linux", "zvuk-worker"]:
        copy(binaries / name, folder / name)
    for name in ["capture.py", "capture_guard.py", "recording_panel.py", "recording_tray.py"]:
        copy(BASE / name, folder / name)
    copy(BASE.parent / "en.json", folder / "en.json")
    for name in ["Cover-0.jpg", "Cover-1.jpg", "Cover-2.jpg", "AppIcon.png", "Silero-LICENSE.txt", "Transcribe-LICENSE.txt"]:
        copy(RESOURCES / name, folder / "Resources" / name)
    meta = sp.check_output(["cargo", "metadata", "--format-version", "1", "--locked", "--offline",
                            "--filter-platform", "x86_64-unknown-linux-gnu"], cwd=BASE / "zvukopis")
    import json
    notices = folder / "licenses"
    notices.mkdir(exist_ok=True)
    with (notices / "rust.txt").open("w") as listing:
        for pkg in json.loads(meta)["packages"]:
            if not pkg["source"]:
                continue
            key = pkg["name"] + "-" + pkg["version"]
            print(key, pkg["license"], pkg["repository"] or "", file=listing)
            for file in Path(pkg["manifest_path"]).parent.iterdir():
                if file.is_file() and file.name.upper().startswith(("COPYING", "LICENSE", "NOTICE")):
                    copy(file, notices / key / file.name)


def deb(stage, args):
    package = stage / "deb"
    folder = package / "usr/lib/zvukopis"
    populate(folder, args.binaries)
    desktop = package / f"usr/share/applications/{APP}.desktop"
    copy(BASE / f"packaging/{APP}.desktop", desktop)
    sp.run(["desktop-file-validate", desktop], check=True)
    icon = package / f"usr/share/icons/hicolor/512x512/apps/{APP}.png"
    icon.parent.mkdir(parents=True)
    sp.run(["convert", RESOURCES / "AppIcon.png", "-resize", "512x512", icon], check=True)
    (package / "usr/bin").mkdir()
    (package / "usr/bin/zvukopis").symlink_to("../lib/zvukopis/zvukopis-linux")
    (package / "DEBIAN").mkdir()
    (package / "DEBIAN/control").write_text(f"""Package: zvukopis
Version: {VERSION}
Architecture: amd64
Maintainer: Zvukopis <alexlnos@users.noreply.github.com>
Section: sound
Priority: optional
Depends: {DEPENDS}
Recommends: pipewire-pulse, xdg-desktop-portal-gnome | xdg-desktop-portal-kde
Description: Local meeting recorder and transcription editor
 Native GTK application with a local speech recognition engine.
""")
    out = args.output / f"Zvukopis-{VERSION}-linux-deb-x64.deb"
    sp.run(["dpkg-deb", "--root-owner-group", "--build", package, out], check=True)
    sp.run(["dpkg-deb", "--info", out], check=True, stdout=sp.DEVNULL)
    return out


def linked_libraries(folder):
    # Resolve trusted, locally built binaries and distribution modules only.
    # The host supplies glibc, the dynamic loader and the graphics driver.
    excluded = re.compile(r"^(ld-linux.*|lib(c|m|pthread|dl|rt|resolv|util|anl|nss_.*)\.so\..*|lib(GL|EGL|GLX|OpenGL|GLdispatch|vulkan)\.so\..*)$")
    found = {}
    for f in folder.rglob("*"):
        if not f.is_file():
            continue
        with f.open("rb") as handle:
            if handle.read(4) != b"\x7fELF":
                continue
        output = sp.check_output(["ldd", f], text=True, env=dict(os.environ, LC_ALL="C"))
        if "not found" in output:
            raise ValueError(f"Missing dependency of {f.name}: {output}")
        for name, path in re.findall(r"^\s*(\S+) => (/[^ ]+) ", output, re.M):
            if not excluded.match(name):
                resolved = Path(path).resolve()
                if not resolved.is_relative_to("/usr/lib"):
                    raise ValueError(f"Unexpected dependency: {resolved}")
                found[name] = resolved
    return found


def flatpak(stage, app, args):
    # Reuse the exact tested native payload. Flatpak manages updates and
    # supplies the sandbox, portals, libc and the graphics drivers.
    build = stage / "flatpak"
    build.mkdir()
    (build / "files").mkdir()
    os.rename(app / "usr", build / "files/usr")
    copy(app / "AppRun", build / "files/AppRun")
    # The runtime's SVG pixbuf loader may require newer librsvg symbols
    # than the ones used by our bundled GTK/FFmpeg stack. Keep them paired.
    pixbuf = LIB / "gdk-pixbuf-2.0/2.10.0"
    svg = pixbuf / "loaders/libpixbufloader-svg.so"
    cache = next(entry for entry in (pixbuf / "loaders.cache").read_text().split("\n\n")
                 if entry.startswith(f'"{svg}"'))
    copy(svg, build / "files/usr/lib" / svg.name)
    (build / "files/usr/lib/pixbuf.cache").write_text(
        cache.replace(str(svg), f"/app/usr/lib/{svg.name}") + "\n\n")
    (build / "files/bin").mkdir()
    wrapper = build / "files/bin/zvukopis"
    wrapper.write_text('#!/bin/sh\nexport GDK_PIXBUF_MODULE_FILE=/app/usr/lib/pixbuf.cache\nexec /app/AppRun "$@"\n')
    wrapper.chmod(0o755)
    copy(app / f"{APP}.desktop",build / f"export/share/applications/{APP}.desktop")
    icon = build / f"export/share/icons/hicolor/512x512/apps/{APP}.png"
    icon.parent.mkdir(parents=True)
    sp.run(["convert",app / f"{APP}.png","-resize","512x512",icon],check=True)
    (build / "metadata").write_text(f"""[Application]
name={APP}
runtime=org.freedesktop.Platform/x86_64/25.08
sdk=org.freedesktop.Sdk/x86_64/25.08
command=zvukopis

[Context]
shared=network;ipc;
sockets=wayland;fallback-x11;pulseaudio;
devices=dri;

[Session Bus Policy]
org.freedesktop.secrets=talk
org.kde.StatusNotifierWatcher=talk
""")
    repo = stage / "flatpak-repo"
    out = args.output / f"Zvukopis-{VERSION}-linux-x64.flatpak"
    # Some restricted build machines cannot launch bubblewrap. The opt-in
    # applies only to checking our own freshly rendered PNG, never to the app.
    validator = ["--disable-sandbox"] if args.local_icon_check else []
    sp.run(["flatpak","build-export","--arch=x86_64",*validator,repo,build,"stable"],check=True)
    sp.run(["flatpak","build-bundle","--runtime-repo=https://flathub.org/repo/flathub.flatpakrepo",
            repo,out,APP,"stable"],check=True)
    return out


def appimage(stage, args):
    runtime = args.runtime.read_bytes()
    if hashlib.sha256(runtime).hexdigest() != RUNTIME_SHA256:
        raise ValueError("Unknown AppImage type-2 runtime")
    app = stage / "AppDir"
    lib = app / "usr/lib"
    binary = app / "usr/bin"
    populate(binary, args.binaries)
    copy(BASE / "packaging/AppRun", app / "AppRun")
    (app / "AppRun").chmod(0o755)
    copy(BASE / f"packaging/{APP}.desktop", app / f"{APP}.desktop")
    copy(RESOURCES / "AppIcon.png", app / f"{APP}.png")
    (app / ".DirIcon").symlink_to(APP + ".png")
    (binary / "zvukopis").symlink_to("zvukopis-linux")
    for tool in ["ffmpeg", "ffprobe", "python3.12", "curl", "secret-tool", "pactl", "parec"]:
        src = Path("/usr/bin") / tool
        copy(src if src.exists() else args.extra / "bin" / tool, binary / tool)
    copy(LIB / "gstreamer1.0/gstreamer-1.0/gst-plugin-scanner", binary / "gst-plugin-scanner")
    # Minimal distributions do not necessarily ship an SVG pixbuf module.
    # AppRun generates the loader cache with the current AppImage mount path.
    copy(LIB / "gdk-pixbuf-2.0/2.10.0/loaders/libpixbufloader-svg.so", lib / "libpixbufloader-svg.so")
    copy(LIB / "gdk-pixbuf-2.0/gdk-pixbuf-query-loaders", binary / "gdk-pixbuf-query-loaders")
    for sub in ["gstreamer-1.0", "gtk-4.0/4.0.0/media", "girepository-1.0", "pipewire-0.3", "spa-0.2"]:
        tree(LIB / sub, lib / sub)
    if not (lib / "gstreamer-1.0/libgstlibav.so").exists():
        copy(args.extra / "lib/x86_64-linux-gnu/gstreamer-1.0/libgstlibav.so",lib / "gstreamer-1.0/libgstlibav.so")
    tree(Path("/usr/lib/python3.12"), lib / "python3.12")
    packages = Path("/usr/lib/python3/dist-packages")
    for item in ["gi", "dbus", "cairo"]:
        tree(packages / item, lib / "python3/dist-packages" / item)
    for item in packages.glob("_dbus*.so"):
        copy(item, lib / "python3/dist-packages" / item.name)
    for sub in ["glib-2.0/schemas", "icons/Adwaita"]:
        tree(Path("/usr/share") / sub, app / "usr/share" / sub)
    links = linked_libraries(app)
    for name, path in links.items():
        copy(path, lib / name)
    # Keep the Ubuntu copyright files together with the software they cover.
    names = {"ffmpeg","curl","python3.12","libpython3.12-stdlib","python3-gi","python3-dbus",
             "python3-cairo","libsecret-tools","pulseaudio-utils","libgtk-4-media-gstreamer","adwaita-icon-theme",
             "libgdk-pixbuf2.0-bin","librsvg2-common","libgdk-pixbuf-2.0-0",
             "gstreamer1.0-libav","gstreamer1.0-pipewire","gstreamer1.0-plugins-base","gstreamer1.0-plugins-good"}
    inventory = sp.run(["dpkg-query", "-S", *sorted(set(links.values()))], capture_output=True, text=True)
    for line in inventory.stdout.splitlines():
        names.add(line.split(":", 1)[0])
    for name in sorted(names):
        for prefix in (Path("/usr"), args.extra):
            source = prefix / "share/doc" / name / "copyright"
            if source.is_file():
                copy(source, binary / "licenses/ubuntu" / name / "copyright")
                break
    sp.run(["mksquashfs",app,stage / "app.sqfs","-all-root","-noappend","-comp","zstd","-processors","4",
            "-no-progress","-quiet"],check=True)
    out = args.output / f"Zvukopis-{VERSION}-linux-appimage-x64.AppImage"
    with out.open("wb") as dest, (stage / "app.sqfs").open("rb") as source:
        dest.write(runtime)
        shutil.copyfileobj(source, dest)
    out.chmod(0o755)
    return out


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--binaries", type=Path, default=BASE / "zvukopis/target/release")
    parser.add_argument("--output", type=Path, required=True)
    parser.add_argument("--runtime", type=Path, help="SHA-256 pinned type-2 runtime; omit to only build the Debian package")
    parser.add_argument("--flatpak", action="store_true", help="Also bundle the portable payload for Flatpak")
    parser.add_argument("--local-icon-check", action="store_true", help="Validate the project PNG locally on builders without user namespaces")
    parser.add_argument("--extra", type=Path, default=Path("/usr"), help="Additional prefix for extracted Ubuntu packages")
    opts = parser.parse_args()
    if opts.flatpak and not opts.runtime:
        parser.error("--flatpak requires --runtime")
    if platform.machine() != "x86_64" or platform.system() != "Linux":
        parser.error("Use an Ubuntu 24.04 x86-64 builder")
    opts.output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="zv-pkg-") as tmp:
        paths = [deb(Path(tmp), opts)]
        if opts.runtime:
            paths.append(appimage(Path(tmp), opts))
        if opts.flatpak:
            paths.append(flatpak(Path(tmp),Path(tmp)/"AppDir",opts))
        for p in paths:
            with p.open("rb") as handle:
                print(p.name, p.stat().st_size, hashlib.file_digest(handle, "sha256").hexdigest())
