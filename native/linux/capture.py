#!/usr/bin/python3
"""Native Linux capture adapter. Control messages only on stdout."""
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import time
import uuid

bundled = Path(sys.executable).resolve().parents[1] / "lib/python3/dist-packages"
if bundled.is_dir() and Path(sys.executable).resolve().parent == Path(__file__).resolve().parent:
    sys.path.insert(0, str(bundled))
import dbus
from dbus.mainloop.glib import DBusGMainLoop
import gi

gi.require_version("Gst", "1.0")
gi.require_version("Gtk", "4.0")
gi.require_version("Gdk", "4.0")
gi.require_version("Adw", "1")
from gi.repository import Adw, Gdk, Gio, GLib, Gst, Gtk

# The packaged interpreter runs in isolated mode (-I).
sys.path.insert(0, str(Path(__file__).resolve().parent))
from capture_guard import Checkpoints, Microphone, NoMicrophone, WARN_BYTES, STOP_BYTES, space_margin
from recording_panel import RecordingPanel
from recording_tray import Tray

translations = {}


def tr(label):
    return translations.get(label, label)


def meeting_title():
    now = time.localtime()
    if translations:
        months = "January February March April May June July August September October November December"
        date = f"{months.split()[now.tm_mon - 1]} {now.tm_mday}"
    else:
        months = "января февраля марта апреля мая июня июля августа сентября октября ноября декабря"
        date = f"{now.tm_mday} {months.split()[now.tm_mon - 1]}"
    return f"{tr('Встреча')} {date}, {time.strftime('%H:%M', now)}"


class Portal:
    name = "org.freedesktop.portal.Desktop"
    path = "/org/freedesktop/portal/desktop"

    def __init__(self):
        self.bus = dbus.SessionBus()
        self.cast = dbus.Interface(self.bus.get_object(self.name, self.path),
                                   "org.freedesktop.portal.ScreenCast")
        self.session = None
        self.fd = None

    def request(self, method, *args, **options):
        request = "zv" + uuid.uuid4().hex
        sender = self.bus.get_unique_name()[1:].replace(".", "_")
        path = f"{self.path}/request/{sender}/{request}"
        loop = GLib.MainLoop()
        response = []

        def receive(code, data):
            response.append((int(code), data))
            loop.quit()

        signal = self.bus.add_signal_receiver(receive, signal_name="Response", bus_name=self.name,
                                              dbus_interface="org.freedesktop.portal.Request", path=path)
        try:
            result = getattr(self.cast, method)(*args, dbus.Dictionary(
                dict(options, handle_token=request), signature="sv"))
            if str(result) != path:
                raise RuntimeError("portal")
            if not response:
                loop.run()
            if response[0][0] != 0:
                raise RuntimeError("permission")
            return response[0][1]
        finally:
            signal.remove()

    def open(self, kind):
        session = self.request("CreateSession", session_handle_token="session" + uuid.uuid4().hex)
        self.session = dbus.ObjectPath(session["session_handle"])
        self.request("SelectSources", self.session, types=dbus.UInt32(kind), multiple=False,
                     cursor_mode=dbus.UInt32(2))
        streams = self.request("Start", self.session, "")["streams"]
        if len(streams) != 1:
            raise RuntimeError("source")
        self.fd = self.cast.OpenPipeWireRemote(self.session, dbus.Dictionary({}, signature="sv")).take()
        return int(streams[0][0]), self.fd

    def close(self):
        if self.fd is not None:
            os.close(self.fd)
            self.fd = None
        if self.session:
            try:
                dbus.Interface(self.bus.get_object(self.name, self.session),
                               "org.freedesktop.portal.Session").Close()
            except dbus.DBusException:
                pass
            self.session = None


def streams():
    raw = subprocess.check_output(["pactl", "-f", "json", "list", "sink-inputs"],
                                  stderr=subprocess.DEVNULL, timeout=2)
    result = {}
    for item in json.loads(raw):
        if item.get("sink") in (None, 4294967295):
            continue
        props = item.get("properties", {})
        binary = props.get("application.process.binary", "")
        if binary.startswith("zvukopis"):
            continue
        title = props.get("application.name", binary) or "Audio"
        idx = int(item["index"])
        result[idx] = (f"{title} · #{idx}", item.get("client"), item["sink"], props.get("object.serial"))
    return result


class WindowSound:
    """Open only the selected playback stream. Never fall back to a monitor mix."""
    def __init__(self, pipe, index, expected, paused):
        if streams().get(index) != expected:
            raise ValueError("stale stream")
        self.source = pipe.get_by_name("isolated")
        self.paused = paused
        self.process = subprocess.Popen(
            ["parec", "--raw", "--format=s16le", "--channels=2", "--rate=48000",
             # PipeWire otherwise reconnects the stream to the default
             # monitor when the selected player disappears.
             "--latency-msec=60", "--property=node.dont-reconnect=true",
             "--property=node.dont-fallback=true", f"--monitor-stream={index}"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        self.watch = GLib.io_add_watch(self.process.stdout.fileno(), GLib.PRIORITY_DEFAULT,
            GLib.IO_IN | GLib.IO_HUP | GLib.IO_ERR, self.read)
        self.tail = b""

    def read(self, fd, condition):
        if condition & GLib.IO_IN:
            data = os.read(fd, 16384)
            if data:
                if self.paused():
                    self.tail = b""
                else:
                    data = self.tail + data
                    size = len(data) // 4 * 4
                    self.tail = data[size:]
                    if size:
                        buf = Gst.Buffer.new_wrapped(data[:size])
                        buf.duration = size * Gst.SECOND // 192000
                        self.source.emit("push-buffer", buf)
                return True
        self.watch = None
        self.source.emit("end-of-stream")
        return False

    def close(self):
        if self.watch:
            GLib.source_remove(self.watch)
        self.process.stdout.close()
        if self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=1)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()


def pipeline(video, mic, system, recording, test=False, isolated=False):
    if not (video or mic or system):
        raise ValueError("audio source required")
    parts = []
    if recording:
        parts.append("matroskamux streamable=true max-cluster-duration=1000000000 name=mux "
                     "! filesink name=file sync=false buffer-mode=unbuffered")
    if video:
        source = "videotestsrc is-live=true" if test else "pipewiresrc name=screen do-timestamp=true always-copy=true"
        parts.append(source + " ! queue ! videoconvert ! videorate ! video/x-raw,framerate=24/1 ! tee name=video")
        if not recording:
            parts.append("video. ! queue leaky=downstream max-size-buffers=1 ! videoscale ! videoconvert ! "
                         "video/x-raw,format=RGBA,width=384,pixel-aspect-ratio=1/1 ! appsink name=preview drop=true max-buffers=1 sync=false wait-on-eos=false")
        if recording:
            parts.append("video. ! queue max-size-time=2000000000 ! videoscale ! videoconvert ! "
                         "video/x-raw,format=I420,width=[2,1920],height=[2,1080] ! vp8enc deadline=1 threads=4 "
                         "target-bitrate=4000000 keyframe-max-dist=48 ! queue ! mux.")
    if recording:
        parts.append("audiomixer name=mix ! audioconvert ! audioresample ! audio/x-raw,rate=48000,channels=2 "
                     "! opusenc bitrate=128000 ! queue ! mux.")
        if not (mic or system):
            parts.append("audiotestsrc is-live=true wave=silence ! audio/x-raw,rate=48000,channels=2 ! queue ! mix.")
    for name, enabled, device in [("mic", mic, "@DEFAULT_SOURCE@"), ("system", system, "@DEFAULT_MONITOR@")]:
        if not enabled:
            continue
        source = "audiotestsrc is-live=true" if test else f"pulsesrc name={name}_input device={device}"
        if name == "system" and isolated:
            source = ("appsrc name=isolated is-live=true format=time do-timestamp=true max-bytes=192000 leaky-type=downstream "
                      "caps=audio/x-raw,format=S16LE,rate=48000,channels=2,layout=interleaved")
        sink = "mix." if recording else "fakesink sync=false"
        parts.append(f"{source} ! queue ! audioconvert ! audioresample ! audio/x-raw,rate=48000,channels=2 "
                     f"! volume name={name} ! level interval=100000000 name={name}_level ! queue ! {sink}")
    return Gst.parse_launch(" ".join(parts))


class Capture:
    def __init__(self, app, options):
        self.options = options
        self.guard = options.pop("guardPlayback", False)
        self.guarded = False
        self.waiting = None
        self.window = Gtk.ApplicationWindow(application=app, title=tr("Запись встречи"), default_width=500)
        self.window.set_titlebar(Gtk.HeaderBar())
        self.window.connect("close-request", self.closing)
        box = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=12, margin_top=20,
                      margin_bottom=20, margin_start=20, margin_end=20)
        self.window.set_child(box)
        self.title = Gtk.Entry(placeholder_text=meeting_title())
        self.title.set_tooltip_text(tr("Название"))
        self.source = Gtk.DropDown.new_from_strings([tr("Экран"), tr("Окно"), tr("Только звук")])
        self.mic = Gtk.CheckButton(label=tr("Микрофон"), active=True)
        self.system = Gtk.CheckButton(label=tr("Системный звук"))
        self.window_sound = None
        self.playback = {}
        self.playback_choice = Gtk.DropDown()
        self.reload = Gtk.Button(icon_name="view-refresh-symbolic", tooltip_text=tr("Обновить список"))
        self.reload.connect("clicked", self.load_streams)
        self.audio_row = Gtk.Box(spacing=6, visible=False)
        self.playback_choice.set_hexpand(True)
        self.audio_row.append(self.playback_choice)
        self.audio_row.append(self.reload)
        self.system.connect("toggled", self.load_streams)
        self.projects = options.pop("projects", [])
        self.project = Gtk.DropDown.new_from_strings([tr("Без проекта")] + [p["name"] for p in self.projects])
        self.project.set_tooltip_text(tr("Проект"))
        self.project.set_selected(next((i+1 for i, p in enumerate(self.projects)
                                        if p["id"] == options.get("project")), 0))
        self.has_model = options.pop("hasModel", True)
        self.has_voices = options.pop("hasVoices", False)
        self.want_transcribe = self.has_model
        self.want_voices = options.pop("voices", False)
        self.updating_options = False
        self.transcribe = Gtk.CheckButton(label=tr("Расшифровать после сохранения"))
        self.voices = Gtk.CheckButton(label=tr("Разделить по спикерам"))
        if not self.has_voices:
            self.voices.set_tooltip_text(tr("В разделе «Модели» скачайте «Разделение по спикерам»."))
        for option in (self.mic, self.system, self.transcribe, self.voices):
            option.connect("toggled", self.post_processing)
        self.levels = {"mic_level": Gtk.LevelBar(), "system_level": Gtk.LevelBar()}
        self.picture = Gtk.Picture(height_request=175, visible=False, can_shrink=True)
        self.state = Gtk.Label(label=tr("Для проверки источников нажмите «Предпросмотр»."), wrap=True, max_width_chars=50)
        self.setup = Gtk.Box(orientation=Gtk.Orientation.VERTICAL, spacing=10)
        self.scroll = Gtk.ScrolledWindow(propagate_natural_height=True, max_content_height=460,
                                         hscrollbar_policy=Gtk.PolicyType.NEVER)
        self.scroll.set_child(self.setup)
        box.append(self.scroll)
        for w in [self.title, self.source, self.mic, self.levels["mic_level"], self.system,
                  self.levels["system_level"], self.audio_row, self.transcribe, self.voices, self.project]:
            self.setup.append(w)
        if not self.has_model:
            self.setup.append(Gtk.Label(wrap=True, xalign=0, max_width_chars=50, label=tr(
                "Запись сохранится без расшифровки. Установите модель в разделе «Модели», чтобы расшифровать её позже.")))
        for w in [self.picture,
                  Gtk.Label(label=tr("Предупредите участников о записи."), wrap=True, xalign=0)]:
            self.setup.append(w)
        self.access = Gtk.Button(label=tr("Настройки доступа"), visible=False)
        self.access.connect("clicked", self.permissions)
        self.setup.append(self.access)
        self.overlay = Gtk.CheckButton(label=tr("Панель поверх окон"))
        self.warning = Gtk.Label(wrap=True, xalign=0, max_width_chars=48, visible=False)
        self.warning.add_css_class("warning")
        self.notice = Gtk.Label(wrap=True, xalign=0, max_width_chars=48, visible=False)
        self.notice.add_css_class("warning")
        self.low_space = False
        self.exit_status = 0
        self.checkpoints = self.microphone = self.mic_branch = None
        self.panel = self.tray = None
        self.muted = self.loading = False
        self.source.connect("notify::selected", self.load_visibility)
        self.overlay.connect("toggled", self.change_visibility)
        self.load_visibility()
        for w in [self.overlay, self.warning, self.notice, self.state]:
            box.append(w)
        actions = Gtk.Box(spacing=8, homogeneous=True)
        box.append(actions)

        def button(label, action):
            b = Gtk.Button(label=tr(label))
            b.connect("clicked", action)
            actions.append(b)
            return b

        self.preview = button("Предпросмотр", lambda _: self.start(False))
        self.record = button("Записать", lambda _: self.start(True))
        self.record.add_css_class("suggested-action")
        self.pause = button("Пауза", self.toggle_pause)
        self.mute = button("Выкл. микрофон", self.toggle_mute)
        self.stop = button("Завершить", self.finish)
        self.stop.add_css_class("destructive-action")
        self.pipe = self.portal = self.lock = self.session = None
        self.paused = self.busy = False
        self.video = None
        self.buttons()
        self.window.present()
        GLib.timeout_add(100, self.tick)

    def permissions(self, _):
        for name in ["gnome-control-center", "systemsettings", "systemsettings5"]:
            path = GLib.find_program_in_path(name)
            if path:
                try:
                    subprocess.Popen([path, "privacy" if name == "gnome-control-center" else "kcm_flatpak"],
                                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
                    return
                except OSError:
                    pass
        self.state.set_text(tr("Откройте настройки конфиденциальности рабочего стола и повторите выбор источника."))

    def load_streams(self, *_):
        visible = self.system.get_active() and self.source.get_selected() == 1
        self.audio_row.set_visible(visible)
        self.playback = {}
        if visible:
            try:
                self.playback = streams()
            except (ValueError, OSError, KeyError, subprocess.SubprocessError):
                pass
            self.playback_choice.set_model(Gtk.StringList.new(
                [tr("Выберите звук приложения")] + [entry[0] for entry in self.playback.values()]))
            self.playback_choice.set_selected(0)

    def visibility_flag(self):
        # A monitor captures all visible surfaces on many desktops. Never
        # inherit permission to show controls from window/audio recordings.
        screen = self.source.get_selected() == 0
        name = ".recording-display-panel" if screen else ".recording-panel-hidden"
        return Path(os.environ["ZVUKOPIS_LIBRARY"]) / name, screen

    def load_visibility(self, *_):
        self.load_streams()
        flag, screen = self.visibility_flag()
        self.loading = True
        self.overlay.set_active(flag.is_file() == screen)
        self.loading = False
        self.show_warning()
        if screen:
            self.state.set_text(tr("При записи экрана окна Звукописи скроются. Если их вернуть, они могут попасть в кадр."))
        elif self.source.get_selected() == 1:
            self.state.set_text(tr("Звук выбирается отдельно. Проверьте приложение и другие вкладки перед записью."))
        else:
            self.state.set_text(tr("Для проверки источников нажмите «Предпросмотр»."))

    def show_warning(self, error=None):
        warn = self.source.get_selected() == 0 and self.overlay.get_active()
        self.warning.set_text(tr(error or "Панель может попасть в запись экрана. Чтобы скрыть её, снимите флажок."))
        self.warning.set_visible(warn or bool(error))

    def change_visibility(self, _):
        if self.loading:
            return
        flag, screen = self.visibility_flag()
        try:
            if self.overlay.get_active() == screen:
                flag.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
                if not flag.exists():
                    flag.touch(mode=0o600, exist_ok=False)
            else:
                flag.unlink(missing_ok=True)
            self.show_warning()
        except OSError:
            self.show_warning("Не удалось запомнить видимость панели.")
        self.update_controls()

    def present(self):
        self.window.unminimize()
        self.window.present()

    def notify_user(self, message):
        self.notice.set_text(tr(message))
        self.notice.set_visible(bool(message))
        if message:
            self.present()

    def check_space(self, margin):
        if margin is None:
            return
        if margin <= STOP_BYTES:
            self.exit_status = 20
            self.finish(None)
        elif margin <= WARN_BYTES and not self.low_space:
            self.low_space = True
            self.notify_user("Мало места на диске. Завершите запись или освободите место.")
        elif margin > WARN_BYTES and self.low_space:
            self.low_space = False
            self.notify_user("")

    def start_controls(self):
        self.pause.grab_focus()
        self.setup.set_visible(False)
        self.scroll.set_visible(False)
        self.window.set_default_size(500, 1)
        self.window.set_title(tr("Управление записью"))
        try:
            self.tray = Tray(self.present, tr("Звукопись"))
        except (dbus.DBusException, RuntimeError, ValueError):
            self.tray = None
        try:
            self.panel = RecordingPanel(self, tr)
        except Exception:
            self.overlay.set_sensitive(False)
            self.show_warning("Панель недоступна. Управляйте записью в этом окне или через значок в трее.")
        self.update_controls()
        if self.panel:
            self.window.minimize()

    def update_controls(self):
        if not self.session:
            return
        shown = self.overlay.get_active() and self.panel is not None
        pause = tr("Продолжить" if self.paused else "Пауза")
        mic = tr("Вкл. микрофон" if self.muted else "Выкл. микрофон")
        self.pause.set_label(pause)
        self.mute.set_label(mic)
        if self.panel:
            self.panel.update(self.paused, self.muted)
            if shown and not self.panel.window.get_visible():
                self.panel.window.present()
            elif not shown:
                self.panel.window.set_visible(False)
        self.update_time()
        if self.tray:
            rows = {1: (pause, lambda: self.toggle_pause(None))}
            rows[2] = (mic, lambda: self.toggle_mute(None))
            if self.panel:
                label = tr("Скрыть панель" if shown else "Показать панель")
                rows[3] = (label, self.toggle_panel)
            rows[4] = (tr("Управление записью"), self.present)
            rows[5] = (tr("Завершить и сохранить"), lambda: self.finish(None))
            rows[6] = (tr("Сохранить и выйти"), lambda: print("quit", flush=True))
            try:
                self.tray.update(rows, self.paused, tr("Звукопись") + " · " +
                                 tr("На паузе" if self.paused else "Идёт запись"))
            except dbus.DBusException:
                self.close_tray()

    def toggle_panel(self):
        if self.session and not self.busy:
            self.overlay.set_active(not self.overlay.get_active())

    def update_time(self):
        seconds = int(self.elapsed + (0 if self.paused else time.monotonic() - self.started))
        clock = f"{seconds // 3600:02}:{seconds // 60 % 60:02}:{seconds % 60:02}"
        label = tr("На паузе" if self.paused else "Запись") + " · " + clock
        if self.state.get_text() != label:
            self.state.set_text(label)
        if self.panel and self.panel.window.get_visible():
            peak = max(0 if self.muted else self.levels["mic_level"].get_value(),
                       self.levels["system_level"].get_value())
            self.panel.tick(clock, peak, self.paused)

    def close_tray(self):
        if self.tray:
            try:
                self.tray.close()
            except dbus.DBusException:
                pass
            self.tray = None

    def close_controls(self):
        self.close_tray()
        if self.panel:
            self.panel.destroy()
            self.panel = None

    def post_processing(self, button=None):
        if self.updating_options or self.session:
            return
        if button == self.transcribe:
            self.want_transcribe = self.transcribe.get_active()
        if button == self.voices:
            self.want_voices = self.voices.get_active()
        editable = not self.busy and not self.pipe
        sound = self.mic.get_active() or self.system.get_active()
        can_transcribe = self.has_model and sound
        can_separate = can_transcribe and self.want_transcribe and self.has_voices
        self.updating_options = True
        try:
            self.transcribe.set_active(can_transcribe and self.want_transcribe)
            self.transcribe.set_sensitive(editable and can_transcribe)
            self.voices.set_active(can_separate and self.want_voices)
            self.voices.set_sensitive(editable and can_separate)
        finally:
            self.updating_options = False

    def buttons(self):
        recording = self.session is not None
        for w in (self.source, self.mic, self.system, self.title, self.transcribe, self.voices, self.project, self.audio_row):
            w.set_sensitive(not self.busy and not self.pipe)
        self.post_processing()
        self.preview.set_visible(not recording)
        self.preview.set_label(tr("Закрыть просмотр" if self.pipe else "Предпросмотр"))
        self.record.set_visible(not recording)
        self.pause.set_visible(recording)
        self.mute.set_visible(recording)
        self.stop.set_visible(recording)
        for b in (self.preview,self.record,self.pause,self.mute,self.stop):
            b.set_sensitive(not self.busy)

    def guard_playback(self, display=False):
        # Wait for the library to pause its players before starting the monitor.
        if not self.guard or self.guarded:
            return
        self.waiting = GLib.MainLoop()
        def timeout():
            self.waiting.quit()
            return False
        token = GLib.timeout_add_seconds(3, timeout)
        if display:
            self.window.minimize()
        print(("display-audio" if self.system.get_active() else "display") if display else "guard", flush=True)
        self.waiting.run()
        self.waiting = None
        if not self.guarded:
            print("release", flush=True)
            raise RuntimeError("player guard")
        GLib.source_remove(token)

    def start(self, recording):
        if self.busy or self.session:
            return
        if self.pipe and not recording:
            self.reset()
            return
        isolated = self.source.get_selected() == 1 and self.system.get_active()
        if isolated and not (0 < self.playback_choice.get_selected() <= len(self.playback)):
            self.state.set_text(tr("Выберите звук приложения или выключите системный звук."))
            return
        if self.source.get_selected() == 2 and not (self.mic.get_active() or self.system.get_active()):
            self.state.set_text(tr("Выберите хотя бы один источник звука."))
            return
        if recording:
            try:
                margin = space_margin(Path(os.environ["ZVUKOPIS_LIBRARY"]) / "Captures")
            except OSError:
                self.state.set_text(tr("Не удалось проверить свободное место на диске."))
                return
            if margin <= STOP_BYTES:
                self.state.set_text(tr("Для записи недостаточно места на диске."))
                return
        self.notify_user("")
        self.busy = True
        self.buttons()
        try:
            kind = self.source.get_selected()
            if kind != 2 and not self.portal:
                self.portal = Portal()
                self.video = self.portal.open(1 if kind == 0 else 2)
            if self.pipe:
                self.destroy_pipeline()
            display = recording and kind == 0
            if display or (self.system.get_active() and not isolated):
                self.guard_playback(display)
            self.access.set_visible(False)
            self.muted = not self.mic.get_active()
            # Keep a detachable mic for mixed recordings. In video-only
            # mode pipeline() supplies a silence clock even if the mic is
            # later removed, so the video and muxer continue to advance.
            separate_mic = recording and bool(self.video or self.system.get_active())
            self.pipe = pipeline(self.video, not self.muted and not separate_mic,
                                 self.system.get_active(), recording, isolated=isolated)
            if separate_mic:
                # Never let an input that can be unplugged supply the muxer's
                # clock. Removing that source would freeze all remaining tracks.
                self.pipe.use_clock(Gst.SystemClock.obtain())
            if isolated:
                index = list(self.playback)[self.playback_choice.get_selected()-1]
                self.window_sound = WindowSound(self.pipe, index, self.playback[index], lambda: self.paused)
            bus = self.pipe.get_bus()
            bus.add_signal_watch()
            bus.connect("message", self.message)
            if self.mic.get_active():
                if separate_mic:
                    self.attach_microphone()
                else:
                    self.microphone = Microphone(Gst, self.pipe)
            if self.video:
                src = self.pipe.get_by_name("screen")
                src.set_property("fd", self.video[1])
                src.set_property("path", str(self.video[0]))
            if recording:
                project = self.project.get_selected()
                self.options["project"] = self.projects[project-1]["id"] if project else None
                # Freeze consent at start. Enabling a microphone later must
                # not enable transcription of a meeting started without sound.
                sound = self.mic.get_active() or self.system.get_active()
                transcribe = sound and self.has_model and self.transcribe.get_active()
                session = dict(self.options, id=str(uuid.uuid4()), created=time.time(),
                               source=["Экран","Окно","Только звук"][kind],
                               title=self.title.get_text().strip() or meeting_title(),
                               transcribe=transcribe,
                               diarize=transcribe and self.has_voices and self.voices.get_active())
                worker = Path(os.environ["ZVUKOPIS_WORKER"])
                data = json.loads(subprocess.check_output([worker], input=json.dumps(
                    {"action":"begin","session":session}).encode(), stderr=subprocess.DEVNULL))
                if not data["ok"]:
                    raise RuntimeError("storage")
                self.session = session
                folder = Path(data["value"])
                self.lock = (folder / "writer.lock").open("wb")
                fcntl.flock(self.lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                self.checkpoints = Checkpoints(folder, bool(self.video))
                if not self.mic.get_active() and not self.system.get_active():
                    (folder / "silent.mkv").write_text("1")
                self.pipe.get_by_name("file").set_property("location", str(self.checkpoints.path))
            self.picture.set_visible(bool(self.video) and not recording)
            self.elapsed = 0.
            self.started = time.monotonic()
            self.state.set_text(tr("Идёт запись" if recording else "Предпросмотр · файл не создаётся"))
            if self.pipe.set_state(Gst.State.PLAYING) == Gst.StateChangeReturn.FAILURE:
                raise RuntimeError("capture")
        except NoMicrophone:
            self.reset()
            self.present()
            self.access.set_visible(True)
            self.state.set_text(tr("Не найден доступный микрофон. Подключите устройство или выберите системный звук."))
        except Exception:
            self.reset()
            self.present()
            self.access.set_visible(True)
            self.state.set_text(tr("Не удалось открыть источник. Проверьте разрешения и доступность PipeWire."))
        finally:
            self.busy = False
            self.buttons()
        # Presentation failure must not tear down an active writer.
        if self.session:
            self.start_controls()
            self.check_space(margin)

    def checkpoint(self, force=False):
        elapsed = self.elapsed + (0 if self.paused else time.monotonic() - self.started)
        try:
            self.check_space(self.checkpoints.poll(elapsed, force))
        except OSError:
            self.exit_status = 21
            self.finish(None)

    def tick(self):
        if self.pipe and not self.busy:
            if self.window_sound and self.window_sound.watch is None:
                if self.session:
                    self.exit_status = 22
                    self.finish(None)
                else:
                    self.reset()
                    self.state.set_text(tr("Доступ к источнику прерван."))
                return True
            if self.microphone:
                try:
                    if self.microphone.check(self.muted) and not self.low_space:
                        self.notify_user("Микрофон переключён на другой доступный вход.")
                except NoMicrophone:
                    if self.session and self.mic_branch:
                        self.lost_microphone()
                    elif self.session:
                        self.exit_status = 22
                        self.finish(None)
                    else:
                        self.reset()
                        self.state.set_text(tr("Доступ к источнику прерван."))
                    return True
            if self.session:
                self.checkpoint()
        if self.pipe and not self.busy and not self.paused:
            if self.session:
                self.update_time()
            elif self.video:
                sample = self.pipe.get_by_name("preview").emit("try-pull-sample", 0)
                if sample:
                    fmt = sample.get_caps().get_structure(0)
                    w, h = fmt.get_value("width"), fmt.get_value("height")
                    b = sample.get_buffer()
                    self.picture.set_paintable(Gdk.MemoryTexture.new(w,h,Gdk.MemoryFormat.R8G8B8A8,
                        GLib.Bytes.new(b.extract_dup(0,b.get_size())),w*4))
        return True

    def toggle_pause(self, _):
        if self.busy or not self.session:
            return
        target = Gst.State.PLAYING if self.paused else Gst.State.PAUSED
        if self.pipe.set_state(target) == Gst.StateChangeReturn.FAILURE:
            self.show_warning("Команда не выполнена. Проверьте устройство записи.")
            self.present()
            return
        if self.paused:
            self.started = time.monotonic()
        else:
            self.elapsed += time.monotonic() - self.started
        self.paused = not self.paused
        self.update_controls()
        if self.paused:
            self.checkpoint(force=True)

    def detach_microphone(self):
        branch, self.mic_branch = self.mic_branch, None
        if self.microphone:
            self.microphone.mute(True)
            self.microphone.close()
            self.microphone = None
        if branch and branch.get_parent():
            branch.set_state(Gst.State.NULL)
            peer = branch.get_static_pad("src").get_peer()
            if peer:
                # Gst.Element.link requested this pad from audiomixer.
                # Retaining a silent, unlinked pad can stall the next EOS.
                mix = self.pipe.get_by_name("mix")
                branch.unlink(mix)
                mix.release_request_pad(peer)
            self.pipe.remove(branch)

    def attach_microphone(self):
        branch = Gst.parse_bin_from_description(
            "pulsesrc name=mic_input ! queue ! audioconvert ! audioresample ! "
            "audio/x-raw,rate=48000,channels=2 ! volume name=mic mute=true ! "
            "level interval=100000000 name=mic_level ! queue", True)
        self.mic_branch = branch
        try:
            self.microphone = Microphone(Gst, branch)
            self.pipe.add(branch)
            if not branch.link(self.pipe.get_by_name("mix")) or not branch.sync_state_with_parent():
                raise NoMicrophone()
            self.microphone.mute(self.muted)
        except Exception:
            self.detach_microphone()
            raise

    def lost_microphone(self):
        self.detach_microphone()
        self.muted = True
        self.mic.set_active(False)
        self.levels["mic_level"].set_value(0)
        self.update_controls()
        self.notify_user("Микрофон недоступен. Запись продолжается без него.")

    def toggle_mute(self, _):
        if self.busy or not self.session:
            return
        if self.microphone is None:
            try:
                self.attach_microphone()
                (self.checkpoints.path.parent / "silent.mkv").unlink(missing_ok=True)
                self.mic.set_active(True)
            except Exception:
                self.detach_microphone()
                self.notify_user("Микрофон недоступен. Запись продолжается без него.")
                return
        self.muted = not self.muted
        self.microphone.mute(self.muted)
        self.update_controls()

    def finish(self, _):
        if self.busy or not self.session:
            return
        self.close_controls()
        self.overlay.set_sensitive(False)
        self.busy = True
        self.buttons()
        self.state.set_text(tr("Завершаем запись…"))
        if self.paused:
            self.pipe.set_state(Gst.State.PLAYING)
        self.pipe.send_event(Gst.Event.new_eos())
        GLib.timeout_add_seconds(10, self.finalize)

    def message(self, bus, msg):
        if not self.pipe or bus != self.pipe.get_bus():
            return
        if msg.type == Gst.MessageType.ERROR and self.session and not self.busy:
            # A source and its queue may both post errors during a disconnect.
            # Ignore stale errors only from elements already detached.
            if msg.src and msg.src != self.pipe and not msg.src.has_as_ancestor(self.pipe):
                return
            if self.mic_branch and msg.src and (
                    msg.src == self.mic_branch or msg.src.has_as_ancestor(self.mic_branch)):
                self.lost_microphone()
                return
        if msg.type in (Gst.MessageType.ERROR,Gst.MessageType.EOS):
            if self.session:
                if msg.type == Gst.MessageType.ERROR and msg.src.get_name() == "file":
                    self.exit_status = 21
                elif not self.busy:
                    self.exit_status = 22
                self.finalize()
            else:
                self.reset()
                self.access.set_visible(True)
                self.state.set_text(tr("Доступ к источнику прерван."))
        elif msg.type == Gst.MessageType.ELEMENT and msg.src.get_name() in self.levels:
            sample = msg.get_structure()
            if sample and sample.get_name() == "level":
                self.levels[msg.src.get_name()].set_value(min(1., 10 ** (max(sample.get_value("peak"))/20)))

    def destroy_pipeline(self):
        if self.window_sound:
            self.window_sound.close()
            self.window_sound = None
        if self.pipe:
            self.pipe.get_bus().remove_signal_watch()
            self.pipe.set_state(Gst.State.NULL)
            self.pipe = None
        if self.guarded:
            self.guarded = False
            try:
                print("release", flush=True)
            except BrokenPipeError:
                pass
        if self.microphone:
            self.microphone.close()
            self.microphone = None
        self.mic_branch = None
        if self.checkpoints:
            try:
                self.checkpoints.close()
            except OSError:
                self.exit_status = 21
            self.checkpoints = None

    def reset(self):
        self.close_controls()
        self.destroy_pipeline()
        if self.lock:
            self.lock.close()
        if self.portal:
            self.portal.close()
        self.portal = self.lock = self.video = self.session = None
        self.paused = self.muted = False
        self.low_space = False
        self.notify_user("")
        for meter in self.levels.values():
            meter.set_value(0)
        self.picture.set_visible(False)
        self.buttons()

    def finalize(self):
        if self.session:
            session = self.session
            self.reset()
            print(json.dumps({"id":session["id"]}),flush=True)
            self.window.destroy()
        return False

    def closing(self, _):
        if self.session or self.busy:
            self.state.set_text(tr("Сначала завершите запись."))
            return True
        self.reset()
        return False


if __name__ == "__main__":
    DBusGMainLoop(set_as_default=True)
    Gst.init(None)
    request = json.loads(sys.stdin.buffer.raw.readline())
    if request.pop("english", False):
        loc = Path(__file__).resolve().with_name("en.json")
        if not loc.exists():
            loc = loc.parent.parent / "en.json"
        translations = json.loads(loc.read_bytes())
    if request.pop("idle", False):
        loop = GLib.MainLoop()
        tray = Tray(lambda: print("open", flush=True), tr("Звукопись"),
                    lambda ok: print("ready" if ok else "absent", flush=True))
        commands = [("Открыть Звукопись", "open"), ("Записать встречу", "record"),
                    ("Открыть последнюю запись", "latest"), ("Выйти", "quit")]
        tray.update({i: (tr(title), lambda key=key: print(key, flush=True))
                     for i, (title, key) in enumerate(commands, 1)}, False, tr("Звукопись"))
        GLib.io_add_watch(sys.stdin.fileno(), GLib.PRIORITY_DEFAULT,
                          GLib.IO_IN | GLib.IO_HUP | GLib.IO_ERR, lambda *_: loop.quit())
        loop.run()
        tray.close()
        sys.exit(0)
    app = Adw.Application(application_id="ru.zvukopis.capture",flags=Gio.ApplicationFlags.NON_UNIQUE)
    theme = request.pop("theme", 0)
    app.connect("startup", lambda _: Adw.StyleManager.get_default().set_color_scheme(
        [Adw.ColorScheme.DEFAULT, Adw.ColorScheme.FORCE_LIGHT, Adw.ColorScheme.FORCE_DARK][theme]))
    ui = None

    def activate(application):
        global ui
        ui = Capture(application, request)

        def control(fd, condition):
            # Closing the parent pipe never stops a recording.
            if condition & GLib.IO_IN:
                commands = os.read(fd, 128)
                if not commands:
                    return False
                if b"G" in commands and ui.waiting:
                    ui.guarded = True
                    ui.waiting.quit()
                if b"F" in commands:
                    if ui.busy and not ui.session:
                        print("busy", flush=True)
                    elif ui.session:
                        ui.finish(None)
                    else:
                        ui.window.close()
                elif b"P" in commands:
                    ui.present()
            return not (condition & (GLib.IO_HUP | GLib.IO_ERR))

        GLib.io_add_watch(sys.stdin.fileno(), GLib.PRIORITY_DEFAULT,
                          GLib.IO_IN | GLib.IO_HUP | GLib.IO_ERR, control)

    app.connect("activate", activate)
    result = app.run([])
    sys.exit(ui.exit_status if ui and ui.exit_status else result)
