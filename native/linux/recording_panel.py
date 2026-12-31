"""Live controls for the GTK capture process. The recorder owns every action."""
import ctypes as ct
from gi.repository import Gdk, GLib, Gtk

CSS = b"""
window.zv-recording { background: #1a1f27; color: white; border-radius: 14px; }
.zv-recording .clock { font-size: 16px; font-weight: 700; font-feature-settings: "tnum"; }
.zv-recording .indicator { color: #ff4956; }
.zv-recording .level { background: #2cd7c3; border-radius: 2px; }
.zv-recording.paused .level { background: #ffae44; }
.zv-recording.paused .indicator, .zv-recording button.muted { color: #ffae44; }
.zv-recording separator { background: #565e69; min-width: 1px; }
.zv-recording button { background: transparent; color: white; min-width: 36px; min-height: 36px;
    padding: 0; border: none; border-radius: 50%; box-shadow: none; }
.zv-recording button:hover { background: #363d48; }
.zv-recording button:active { background: #454f5c; }
.zv-recording button:focus-visible { outline: 2px solid #84caff; outline-offset: -2px; }
.zv-recording button.finish { background: #cf2835; }
.zv-recording button.finish:hover { background: #e73342; }
"""


def pin_x11(window):
    """Request ABOVE from the window manager; never grab input or bypass Wayland."""
    surface = window.get_surface()
    if not surface or not hasattr(surface, "get_xid"):
        return False
    # GTK 4 no longer exposes set_keep_above. Use the standard EWMH client
    # message only on X11. A second connection keeps GTK's event queue intact.
    class ClientMessage(ct.Structure):
        _fields_ = [("type", ct.c_int), ("serial", ct.c_ulong), ("send_event", ct.c_int),
                    ("display", ct.c_void_p), ("window", ct.c_ulong), ("message_type", ct.c_ulong),
                    ("format", ct.c_int), ("data", ct.c_long * 5)]

    class Event(ct.Union):
        _fields_ = [("client", ClientMessage), ("pad", ct.c_long * 24)]

    try:
        lib = ct.CDLL("libX11.so.6")
    except OSError:
        return False
    ptr, xid = ct.c_void_p, ct.c_ulong
    lib.XOpenDisplay.argtypes, lib.XOpenDisplay.restype = [ct.c_char_p], ptr
    lib.XDefaultRootWindow.argtypes, lib.XDefaultRootWindow.restype = [ptr], xid
    lib.XInternAtom.argtypes, lib.XInternAtom.restype = [ptr, ct.c_char_p, ct.c_int], xid
    lib.XSendEvent.argtypes = [ptr, xid, ct.c_int, ct.c_long, ct.POINTER(Event)]
    lib.XMoveWindow.argtypes = [ptr, xid, ct.c_int, ct.c_int]
    lib.XCloseDisplay.argtypes = [ptr]
    display = lib.XOpenDisplay(None)
    if not display:
        return False
    try:
        root = lib.XDefaultRootWindow(display)
        win = surface.get_xid()
        event = Event()
        event.client.type = 33  # ClientMessage
        event.client.display = display
        event.client.window = win
        event.client.message_type = lib.XInternAtom(display, b"_NET_WM_STATE", 0)
        event.client.format = 32
        event.client.data[0] = 1  # ADD
        event.client.data[1] = lib.XInternAtom(display, b"_NET_WM_STATE_ABOVE", 0)
        event.client.data[3] = 1  # application
        lib.XSendEvent(display, root, 0, (1 << 19) | (1 << 20), ct.byref(event))
        monitor = surface.get_display().get_monitor_at_surface(surface)
        if monitor:
            area = monitor.get_workarea() if hasattr(monitor, "get_workarea") else monitor.get_geometry()
            scale = surface.get_scale_factor()
            x = area.x + max(0, (area.width - surface.get_width()) // 2)
            y = area.y + max(0, area.height - surface.get_height() - 24)
            lib.XMoveWindow(display, win, x * scale, y * scale)
    finally:
        lib.XCloseDisplay(display)
    return False


class RecordingPanel:
    def __init__(self, recorder, tr):
        self.tr = tr
        self.window = Gtk.ApplicationWindow(application=recorder.window.get_application(),
                                            title=tr("Управление записью"), resizable=False,
                                            decorated=False)
        self.window.add_css_class("zv-recording")
        self.window.connect("close-request", self.hide_requested)
        self.window.connect("map", lambda w: GLib.idle_add(pin_x11, w))
        self.style = Gtk.CssProvider()
        self.style.load_from_data(CSS)
        Gtk.StyleContext.add_provider_for_display(self.window.get_display(), self.style,
                                                  Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION)
        row = Gtk.Box(spacing=4, margin_top=9, margin_bottom=9, margin_start=12, margin_end=9)
        self.window.set_child(row)
        handle = Gtk.WindowHandle(tooltip_text=tr("Перетащить панель"))
        handle.set_cursor_from_name("grab")
        drag = Gtk.Box(spacing=10, margin_start=4, margin_end=7)
        handle.set_child(drag)
        self.signal = Gtk.Image()
        self.signal.add_css_class("indicator")
        self.time = Gtk.Label(label="00:00:00")
        self.time.add_css_class("clock")
        drag.append(self.signal)
        drag.append(self.time)
        meter = Gtk.Box(spacing=2, height_request=24, valign=Gtk.Align.CENTER)
        self.bars = []
        self.samples = [3] * 14
        for _ in self.samples:
            bar = Gtk.Box(width_request=2, height_request=3, valign=Gtk.Align.CENTER)
            bar.add_css_class("level")
            meter.append(bar)
            self.bars.append(bar)
        drag.append(meter)
        row.append(handle)
        row.append(Gtk.Separator(orientation=Gtk.Orientation.VERTICAL, height_request=24,
                                 valign=Gtk.Align.CENTER, margin_end=3))

        def button(action):
            widget = Gtk.Button()
            widget.connect("clicked", action)
            row.append(widget)
            return widget

        self.mic = button(recorder.toggle_mute)
        self.pause = button(recorder.toggle_pause)
        self.stop = button(recorder.finish)
        self.stop.add_css_class("finish")
        self.describe(self.stop, "media-playback-stop", "Завершить и сохранить")
        self.hide = button(lambda _: recorder.overlay.set_active(False))
        self.describe(self.hide, "pan-down", "Скрыть панель")

    def hide_requested(self, _):
        self.hide.emit("clicked")
        return True

    def describe(self, button, icon, label):
        button.set_icon_name(icon + "-symbolic")
        button.set_tooltip_text(self.tr(label))
        button.update_property([Gtk.AccessibleProperty.LABEL], [self.tr(label)])

    def update(self, paused, muted):
        self.signal.set_from_icon_name("media-playback-pause-symbolic" if paused else "media-record-symbolic")
        self.signal.set_tooltip_text(self.tr("На паузе" if paused else "Идёт запись"))
        (self.window.add_css_class if paused else self.window.remove_css_class)("paused")
        (self.mic.add_css_class if muted else self.mic.remove_css_class)("muted")
        self.describe(self.mic, "microphone-sensitivity-muted" if muted else "audio-input-microphone",
                      "Вкл. микрофон" if muted else "Выкл. микрофон")
        self.describe(self.pause, "media-playback-start" if paused else "media-playback-pause",
                      "Продолжить" if paused else "Пауза")

    def tick(self, clock, peak, paused):
        if self.time.get_text() != clock:
            self.time.set_text(clock)
        self.samples = [3] * len(self.bars) if paused else self.samples[1:] + [3 + round(21 * peak**0.5)]
        for bar, height in zip(self.bars, self.samples):
            bar.set_size_request(2, height)

    def destroy(self):
        Gtk.StyleContext.remove_provider_for_display(self.window.get_display(), self.style)
        self.window.destroy()
