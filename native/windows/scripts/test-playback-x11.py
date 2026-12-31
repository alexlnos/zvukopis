#!/usr/bin/env python3
"""Regression test for returning from WinUI's player to the two-card test project."""

import argparse
import io
import os
import subprocess
import time

from PIL import Image


def command(*args):
    return subprocess.check_output(args, timeout=10)


def viewer():
    active = command("xdotool", "getactivewindow").strip().decode()
    if b'"gvncviewer"' not in command("xprop", "-id", active, "WM_CLASS"):
        raise RuntimeError("The active window must be the isolated VM viewer")


def frame():
    viewer()
    png = command("import", "-window", "root", "-crop", "1264x744+9+49", "+repage", "png:-")
    return Image.open(io.BytesIO(png)).convert("RGB")


def click(x, y):
    viewer()
    command("xdotool", "mousemove", str(x + 9), str(y + 49), "click", "1")


def blue(pixel):
    r, g, b = pixel
    return r < 45 and g > 55 and b > 120 and b - g > 40


def transport(im):
    # Center of the accent playback button; video adds a taller preview.
    return next((y for y in (325, 396) if blue(im.getpixel((171, y)))), None)


def editor(im):
    return blue(im.getpixel((1176, 56))) and transport(im) is not None


def gallery(im):
    # Both cards have bundled art. The Record action is now enabled.
    def artwork(x):
        rgb = im.getpixel((x, 233))
        return max(rgb) - min(rgb) > 55
    return (not editor(im) and artwork(346) and artwork(655)
            and min(im.getpixel((1000, 580))) > 200)


def progress(im):
    # Audio uses the waveform slider. In video mode the native transport
    # bar is overlaid towards the bottom of the preview.
    if transport(im) == 325:
        return sum(blue(im.getpixel((x, 258))) for x in range(26, 485))
    return max(sum(blue(im.getpixel((x, y))) for x in range(30, 466))
               for y in range(248, 319))


def wait_for(condition, description):
    deadline = time.monotonic() + 14
    while time.monotonic() < deadline:
        image = frame()
        if condition(image):
            return image
        time.sleep(.25)
    raise AssertionError(description)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--video-column", type=int, choices=(2, 3), default=2)
    args = parser.parse_args()
    if os.environ.get("ZV_TEST_PRIVATE_DISPLAY") != "1" or os.environ.get("DISPLAY") != ":98":
        raise SystemExit("Run only on the isolated :98 display with ZV_TEST_PRIVATE_DISPLAY=1")
    wait_for(gallery, "Open the two-recording project first")
    for cycle in range(10):
        click(391 + (args.video_column - 1) * 280 if cycle % 2 == 0 else 391, 256)
        page = wait_for(editor, "Editor did not open")
        time.sleep(1.5)
        click(728, 331)  # second phrase
        time.sleep(.4)
        click(310, transport(page))
        command("xdotool", "mousemove", "285", "361")  # show media controls
        start = progress(wait_for(lambda im: editor(im) and progress(im) > 21, "Seek failed"))
        wait_for(lambda im: editor(im) and progress(im) > start + 5, "Player did not advance")
        click(189, transport(page))
        time.sleep(.5)
        click(39, 59)
        wait_for(gallery, "Gallery did not return after playback")
        print(f"OK: playback and return {cycle + 1}/10", flush=True)
    time.sleep(4)
    if not gallery(frame()):
        raise AssertionError("Gallery disappeared after closing the final player")


if __name__ == "__main__":
    main()
