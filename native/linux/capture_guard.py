"""Durability checks and microphone routing for GTK recording sessions."""
from concurrent.futures import ThreadPoolExecutor
import os
import time


WARN_BYTES = 1024 << 20
STOP_BYTES = 256 << 20
SYNC_SECONDS = 3


def space_margin(folder, seconds=0, size=0, video=False):
    # The original remains until the final MP4 is indexed. Reserve the
    # larger of the observed source size and an estimated output bitrate.
    while not folder.exists() and folder.parent != folder:
        folder = folder.parent
    media = max(int(seconds * (520_000 if video else 20_000)), size)
    stat = os.statvfs(folder)
    return stat.f_bavail * stat.f_frsize - media


class Checkpoints:
    """Sync the unbuffered sink's inode off the GTK thread. Never queue a backlog."""
    def __init__(self, folder, video):
        self.path = folder / "capture.mkv"
        self.video = video
        self.pending = None
        self.next_sync = time.monotonic() + SYNC_SECONDS
        self.pool = ThreadPoolExecutor(max_workers=1)
        self.fd = os.open(self.path, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
        try:
            # Persist the name before starting the stream.
            directory = os.open(folder, os.O_RDONLY | os.O_DIRECTORY)
            try:
                os.fsync(directory)
            finally:
                os.close(directory)
        except OSError:
            os.close(self.fd)
            raise

    def _flush(self, elapsed):
        os.fdatasync(self.fd)
        stat = os.fstat(self.fd)
        if not os.path.samestat(stat, self.path.lstat()):
            raise OSError("capture file replaced")
        return space_margin(self.path.parent, elapsed, stat.st_size, self.video)

    def poll(self, elapsed, force=False):
        now = time.monotonic()
        if force:
            self.next_sync = now
        margin = None
        if self.pending and self.pending.done():
            completed, self.pending = self.pending, None
            margin = completed.result()
        if self.pending is None and now >= self.next_sync:
            self.next_sync = now + SYNC_SECONDS
            self.pending = self.pool.submit(self._flush, elapsed)
        return margin

    def close(self):
        # Called after EOS or pipeline shutdown, before releasing writer.lock.
        try:
            self.pool.shutdown(wait=True)
            os.fdatasync(self.fd)
            if self.pending:
                self.pending.result()
        finally:
            os.close(self.fd)


class NoMicrophone(Exception):
    pass


class Microphone:
    """Follow PulseAudio/pipewire-pulse routing, without changing system defaults."""
    def __init__(self, gst, pipeline):
        self.source = pipeline.get_by_name("mic_input")
        self.volume = pipeline.get_by_name("mic")
        self.provider = gst.DeviceProviderFactory.get_by_name("pulsedeviceprovider")
        self.moving = False
        self.unverified = False
        self.next_check = 0
        self.target = None
        self.handler = None
        if self.provider is None or not self.provider.start():
            raise NoMicrophone()
        try:
            self.available = self.inputs()
            if not self.available:
                raise NoMicrophone()
            self.active = self.available[0]
            self.source.set_property("device", self.active)
            self.handler = self.source.connect("notify::current-device", self.route_changed)
        except Exception:
            self.close()
            raise

    def inputs(self):
        devices = []
        for device in self.provider.get_devices():
            if device.get_device_class() != "Audio/Source":
                continue
            props = device.get_properties()
            source = device.create_element(None)
            name = source.get_property("device") if source else None
            if not name or not props or name.endswith(".monitor") or props.get_string("device.class") == "monitor":
                continue
            if props.get_boolean("is-default")[1]:
                devices.insert(0, name)
            else:
                devices.append(name)
        return devices

    def route_changed(self, *_):
        # Pulse may emit this on its own thread. Do not query the provider or
        # touch GTK here. Close only this app's local mic gate until checked.
        self.unverified = True
        self.volume.set_property("mute", True)
        self.next_check = 0

    def mute(self, muted):
        self.volume.set_property("mute", muted or self.moving or self.unverified)

    def check(self, muted):
        now = time.monotonic()
        if now < self.next_check:
            return False
        self.next_check = now + .25
        bus = self.provider.get_bus()
        if bus.pop():
            while bus.pop():
                pass
            self.available = self.inputs()
        verify = self.unverified
        self.unverified = False
        current = self.source.get_property("current-device")
        if current in self.available:
            # Pulse usually migrates the existing stream automatically.
            changed = current != self.active
            self.active, self.target = current, None
            if self.moving or verify:
                self.moving = False
                self.mute(muted)
            return changed
        # Some servers briefly move the stream to a sink monitor on unplug.
        # Silence this branch until the replacement has been verified.
        if not self.moving:
            self.moving = True
            self.mute(muted)
            self.deadline = now + 2
        if now > self.deadline:
            raise NoMicrophone()
        if self.available and self.target != self.available[0]:
            self.target = self.available[0]
            self.source.set_property("device", self.target)
        return False

    def close(self):
        if self.handler:
            self.source.disconnect(self.handler)
        self.provider.stop()
