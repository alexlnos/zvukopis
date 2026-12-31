#!/usr/bin/env python3
"""End-to-end idle tray, recovery when watcher exits, and confirmed save on quit."""
import argparse
import json
import os
from pathlib import Path
import subprocess as sp
import tempfile
import time
import dbus
import dbus.service
from dbus.mainloop.glib import DBusGMainLoop
from gi.repository import GLib

parser = argparse.ArgumentParser()
parser.add_argument("app", type=Path)
parser.add_argument("--shots", type=Path)
args = parser.parse_args()
assert __debug__ and os.getenv("ZV_TEST_PRIVATE_DISPLAY") == "1" and os.getenv("DBUS_SESSION_BUS_ADDRESS")
assert os.environ.get("PULSE_SERVER", "").startswith("unix:")
assert sp.check_output(["pactl", "get-default-source"], text=True).strip() == "zv_test.monitor"
assert len(sp.check_output(["pactl", "list", "short", "sources"], text=True).splitlines()) == 1
module = sp.check_output(["pactl", "load-module", "module-remap-source",
                          "master=zv_test.monitor", "source_name=zv_mic"], text=True).strip()
assert module.isdigit()
DBusGMainLoop(set_as_default=True)
bus = dbus.SessionBus()
service = "org.kde.StatusNotifierWatcher"
name = dbus.service.BusName(service, bus=bus, do_not_queue=True)
context = GLib.MainContext.default()
registrations = []


class Watcher(dbus.service.Object):
    @dbus.service.method(service, in_signature="s", out_signature="", sender_keyword="sender")
    def RegisterStatusNotifierItem(self, path, sender=None):
        registrations.append(sender)


def pump(seconds):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        context.iteration(False)
        time.sleep(.01)


def wait_until(predicate, limit=12):
    end = time.monotonic()+limit
    while not predicate():
        if time.monotonic() > end:
            raise AssertionError(predicate)
        pump(.1)


def send(n):
    menu = bus.get_object(registrations[-1], "/Menu", introspect=False)
    menu.Event(n, "clicked", 0, 0, signature="isvu", dbus_interface="com.canonical.dbusmenu")
    pump(.8)


def x(*argv):
    return sp.check_output(["xdotool", *map(str, argv)], timeout=8, text=True).strip()


def shot(title):
    if args.shots:
        args.shots.mkdir(mode=0o700, exist_ok=True)
        sp.run(["import", "-window", "root", args.shots / (title+".png")], timeout=8, check=True)


def visible():
    return sp.run(["xdotool", "search", "--onlyvisible", "--class", "^zvukopis(-linux)?$"],
                  stdout=sp.DEVNULL).returncode == 0


def geometry(win):
    g = dict(line.split("=") for line in x("getwindowgeometry", "--shell", win).splitlines())
    return tuple(int(g[key]) for key in ("X", "Y", "WIDTH", "HEIGHT"))


watcher = Watcher(name, "/StatusNotifierWatcher")
with tempfile.TemporaryDirectory(prefix="zv-tray-test-") as home:
    root = Path(home)
    env = dict(os.environ, HOME=home, XDG_CONFIG_HOME=home, XDG_CACHE_HOME=home,
               XDG_DATA_HOME=home, GTK_A11Y="none", GSK_RENDERER="cairo", GSETTINGS_BACKEND="memory",
               ZVUKOPIS_RESOURCES=str(Path(__file__).resolve().parents[3] / "Resources"),
               ZVUKOPIS_NO_NETWORK="1", ZVUKOPIS_LIBRARY=home)
    wm = sp.Popen(["openbox"], env=env)
    pump(.7)
    proc = sp.Popen([args.app.resolve()], env=env)
    try:
        wait_until(lambda: visible() and registrations)
        pump(.5)
        main = x("search", "--onlyvisible", "--class", "^zvukopis(-linux)?$").splitlines()[-1]
        x("windowactivate", "--sync", main, "key", "alt+F4")
        pump(.6)
        assert not visible() and proc.poll() is None
        send(1)
        assert visible()
        print("OK idle tray reopen", flush=True)
        x("windowactivate", "--sync", main, "key", "alt+F4")
        pump(.5)
        bus.release_name(service)
        wait_until(visible)
        assert not bus.request_name(service, dbus.bus.NAME_FLAG_DO_NOT_QUEUE) == dbus.bus.REQUEST_NAME_REPLY_EXISTS
        wait_until(lambda: len(registrations) == 2)
        print("OK tray watcher restart", flush=True)
        send(2)
        pump(1.3)
        shot("setup")
        win = x("search", "--onlyvisible", "--name", "Запись встречи").splitlines()[-1]
        left, top, w, h = geometry(win)
        print("Setup geometry", left, top, w, h, flush=True)
        x("mousemove", left+120, top+130, "click", 1, "sleep", .3, "key", "End", "Return")
        pump(.3)
        x("mousemove", left+38, top+228, "click", 1)
        pump(.2)
        shot("audio")
        left, top, w, h = geometry(win)
        x("mousemove", left+3*w//4, top+h-56, "click", 1)
        wait_until(lambda: len(registrations) == 3, 22)
        pump(1.5)
        send(1)
        send(6)
        shot("confirm")
        x("key", "Escape")
        pump(.5)
        assert proc.poll() is None
        send(6)
        pump(.4)
        left, top, w, h = geometry(main)
        x("mousemove", left+w//2+80, top+h//2+65, "click", 1)
        wait_until(lambda: proc.poll() is not None, 22)
        assert proc.returncode == 0
        rec = json.loads((root/"Library.json").read_bytes())["recordings"]
        assert len(rec) == 1 and rec[0]["media"]["duration"] > 1
        assert not list((root/"Captures").glob("*/pending.json"))
        print("OK paused recording, cancel, save and quit, committed media and cleanup")
    except Exception:
        shot("error")
        raise
    finally:
        for p in (proc, wm):
            if p.poll() is None:
                p.terminate()
                p.wait(timeout=8)
        sp.run(["pactl","unload-module",module],check=True)
