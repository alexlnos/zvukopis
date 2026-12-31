# Zvukopis for Linux

Native GTK 4 + libadwaita interface over `zvuk-core`; no WebView or HTML UI.
The media library, sequential local ASR queue, editor, capture and assistant
share a Rust store. The GTK capture window runs in a separate process with
GObject Introspection, GStreamer and the system screencast portal.

## Requirements

- Rust 1.96 or newer for the native CPU speaker engine;
- GTK 4.14, libadwaita 1.5 and their development packages;
- CMake and a C++ compiler for the pinned recognition engine;
- FFmpeg/FFprobe for media decoding and cover extraction; GTK's GStreamer
  backend for playback. On Ubuntu install `libgtk-4-media-gstreamer`,
  `gstreamer1.0-plugins-good` and `gstreamer1.0-libav` for MP3 and H.264/AAC
  MP4 playback. Check `gst-inspect-1.0 avdec_h264` and `gst-inspect-1.0 avdec_aac`
  if a video transcribes but will not play;
- `curl` with HTTPS support for downloads started from the Models dialog;
- Python 3, PyGObject, python3-dbus, GTK/Adw/GStreamer typelibs,
  gstreamer1.0-pipewire, xdg-desktop-portal and its desktop backend for capture;
- libsecret-tools for optional key storage; single-use keys stay in memory;
- CUDA only when explicitly building the `cuda` ASR feature of the core.

From the repository root:

```sh
cargo test --locked --manifest-path native/linux/zvukopis/Cargo.toml
cargo build --release --locked --manifest-path native/linux/zvukopis/Cargo.toml
native/linux/zvukopis/target/release/zvukopis-linux
```

`ZVUKOPIS_LIBRARY` selects an isolated storage directory. Use it for tests so
that the normal media library is not changed. `ZVUKOPIS_RESOURCES` selects the
shared `Resources` directory; packaged builds instead discover `Resources`
next to the executable automatically.

The current shell preserves the macOS library composition. One background worker
processes imports; UI-thread completion applies the managed media, transcript,
date and waveform. The editor uses a virtualized `gtk::ListView`, native media
playback, shared Rust text edits, Undo/Redo and shared Rust export. Build both
binaries so that `zvuk-worker` is next to the GUI. CPU recognition is enabled
by default. `--features cuda` enables
the NVIDIA backend.

### Packages and capture checks

Use an Ubuntu 24.04 x86-64 CPU builder with the packages in
`.github/workflows/native.yml`. From the repository root:

```sh
python3 native/linux/scripts/test-capture.py native/linux/zvukopis/target/release/zvuk-worker
python3 native/linux/scripts/test-long-meeting.py native/linux/zvukopis/target/release/zvuk-worker
python3 native/linux/scripts/package.py --output dist/native --runtime /path/to/runtime-x86_64 --flatpak
ZV_TEST_PRIVATE_DISPLAY=1 xvfb-run -a -s "-screen 0 1360x850x24" dbus-run-session -- \
  python3 native/linux/scripts/test-package.py dist/native
```

`test-long-meeting.py` uses Python 3.11+, FFmpeg with libvpx, libopus and
libx264, and FFprobe. It generates a 30-minute, five-second VP8/Opus stream
in a temporary library, with a simultaneous flash and tone every minute.
The worker converts the recording to H.264/AAC. The test checks that cleanup
waits for the library commit, verifies the file digest and waveform, and
decodes the saved MP4 from beginning to end. It checks all 31 markers for
absolute A/V skew below 80 ms and a spread below 50 ms. `--minutes 120` and
`--minutes 240` test two or four hours plus a five-second tail. This accelerated check covers
file processing. Real-time capture, device clocks and unplugging a microphone
require a separate hardware test.

For the interruption and large library regressions, run from the repository root

```sh
python3 native/tests/check_recovery.py native/linux/zvukopis/target/release/zvuk-worker
ZV_TEST_PRIVATE_DISPLAY=1 xvfb-run -a -s "-screen 0 1400x880x24 -nolisten tcp" \
  dbus-run-session -- python3 native/linux/scripts/test-library-recovery.py \
  native/linux/zvukopis/target/release/zvukopis-linux
```

The first test cuts an MP4 during a fragment and retries a failed audio
conversion. The second opens the real GTK window twice with 10,000 synthetic
records in 100 projects plus a truncated MKV. It checks the saved index,
the recovered project assignment and the absence of duplicate media.

The runtime comes from `AppImage/type2-runtime` on GitHub. Its SHA-256 is
pinned in `scripts/package.py`. A new upstream build requires review before
changing the pin. Omitting `--runtime` builds the `.deb` only. `--extra` can
point at the `usr/` prefix of verified Ubuntu packages extracted on a build
machine. `--local-icon-check` is restricted to the project's own icon when
the builder cannot create user namespaces. It does not change runtime isolation.

The Debian package declares its dependencies. The portable variant bundles
the GTK and GStreamer stacks, FFmpeg tools, the Python capture runtime and
native libraries. It requires a compatible glibc, video drivers and a desktop
session with a portal and PulseAudio or pipewire-pulse. Flatpak uses
`org.freedesktop.Platform//25.08` and handles its own upgrades. The AppImage
and Flatpak builds target x86-64 on systems at least as new as the builder.
See [desktop downloads](../../README.md#downloads) for the current packages.

### Updates and recovery

The DEB and AppImage builds ask before installing a signed update. A separate
process verifies the cached release and stages it locally. The running app
checks for recording, pending writes, model operations, open editors, exports
and active jobs before handing off. The replacement must load its library
and map the main window before acknowledging startup. The installer does
not terminate an existing session or migrate the user's media.

- **AppImage** requires a writable directory with hard link support. The old
  image stays beside the executable under a unique hidden backup name.
  If startup fails the old image is restored and reopened.
- **DEB** updates the current user's application only. The system package
  stays under the distribution's control. The launcher verifies a private
  copy of the selected signed DEB before extracting a runtime in
  `Updates/linux`. It switches the selection only after a successful first
  launch. A newer or equal system package takes priority. No maintainer
  scripts or privileged operations are involved.
- **Flatpak** checks the signed `Zvukopis-linux-x64.json` manifest and
  downloads `Zvukopis-<version>-linux-x64.flatpak`. The app verifies the
  signed target, version, size and SHA-256 again after confirmation.
  Opening Zvukopis from its regular desktop icon uses the system installer
  through the file portal. Confirm the installation in your software center,
  then restart the app. The optional
  [update helper](scripts/update-flatpak.py) runs outside the sandbox, with
  Python 3.11+, Flatpak and OSTree. It supports an existing x86-64 stable
  user installation, checks the deployed commit, runtime and permissions,
  and keeps a backup in `$XDG_STATE_HOME/zvukopis/flatpak` or
  `~/.local/state/zvukopis/flatpak`. Use a version from the trusted release.

For a standalone Flatpak bundle installed with `--user`, you can opt into
automatic restart and rollback. Install OpenSSL 3 on the host, close
Zvukopis and run the helper as your regular user from the repository root.
Keep the terminal open while working.

```sh
python3 native/linux/scripts/update-flatpak.py --launch
```

Select **Установить** in the app to approve an update. After a clean exit,
the helper independently checks the Ed25519 signature and bundle bytes in
the app's private cache, saves the previous commit and starts the update.
The new version must open the library and show its main window. If startup
fails, the helper restores the saved version once the application has
closed. A successful restart keeps managed updates available. Quitting
normally ends the helper. Use `--launch` again for a later session. This
command installs neither a background service nor a login item.

To apply a specific version with the app closed, choose one of the following
commands. For an offline bundle, obtain its SHA-256 independently from the
trusted release.

```sh
python3 native/linux/scripts/update-flatpak.py --version "$VERSION"
python3 native/linux/scripts/update-flatpak.py --version "$VERSION" --bundle "$BUNDLE" --sha256 "$SHA256"
```

The Flatpak tests use temporary repositories and disposable OpenSSL 3 keys.
The real CLI cases need Flatpak, OSTree and GnuPG. They simulate the
application startup receipt.
The GTK interaction test uses a private display, synthetic media and an
offline assistant process. Run the commands from the repository root.

```sh
python3 -B native/linux/scripts/test-update-flatpak.py --real
ZV_TEST_PRIVATE_DISPLAY=1 xvfb-run -a -s "-screen 0 1400x880x24 -nolisten tcp" \
  dbus-run-session -- python3 native/linux/scripts/test-library-actions.py \
  native/linux/zvukopis/target/release/zvukopis-linux
```

`scripts/test-recording-ui.py` requires a private X11 or Wayland display and D-Bus session,
an isolated PulseAudio server at `PULSE_SERVER=unix:…`, `pactl`, and a null
sink named `zv_test` playing a test tone. It refuses to run if the default
input is not the monitor for that sink. Set `ZV_TEST_PRIVATE_DISPLAY=1` and
pass the extracted `usr/lib/zvukopis` directory. No microphone is required.
The test uses a tray watcher on the private bus and a second D-Bus client
to verify the menu. It covers portal refusal, saving with no model, a frozen
clock on pause, mute, hide, restore, resume and a duplicate stop.

`test-device-loss.py` starts its own PulseAudio server without hardware,
removes a simulated headset and checks that the fallback input stays muted
until the user unmutes it. It also forces an invalid move to a system
monitor and checks that the microphone route is restored. Each run tests
one more failure. These cover server loss, removal of the final input,
simulated low space during pause, a disk sync failure and microphone loss
during mixed or initially silent video capture.

The Flatpak check runs an already installed build on a private display, with a
temporary library inside the sandbox and networking disabled. It fails on
missing SVG loader symbols. Pass the expected OSTree commit as an optional
argument. Run both in a disposable Ubuntu account with Xvfb, Openbox,
xdotool, PulseAudio, pactl and gst-launch-1.0 available.

```sh
for failure in server last-input disk write mixed video silent-start; do
  ZV_TEST_PRIVATE_DISPLAY=1 xvfb-run -a dbus-run-session -- \
    python3 native/linux/scripts/test-device-loss.py /usr/lib/zvukopis --failure "$failure" || exit 1
done
ZV_TEST_PRIVATE_DISPLAY=1 timeout 105 xvfb-run -a dbus-run-session -- \
  bash native/linux/scripts/test-flatpak-ui.sh
```

Run `bash native/linux/scripts/test-wayland.sh kwin /usr/lib/zvukopis`
or substitute `gnome` for `kwin` on a test machine with the corresponding
compositor installed. The script creates a private session bus, a headless
Wayland display, an isolated PulseAudio server and a GStreamer test tone.
The screencast denial and tray host are simulated. Check the system picker,
panel placement and real device permissions separately.

The capture process runs with Python isolation (`-I`). Keep `capture_guard.py`,
`recording_panel.py` and `recording_tray.py` beside `capture.py`. The library sends the initial JSON
line, then writes a byte to show the existing controls on demand. No tray host
is required. On X11 the panel requests the above state. On Wayland the
compositor decides placement. Whole-screen capture has its own opt-in because
the panel can appear in the recording.

The writer uses unbuffered streamable Matroska and requests a disk sync
every three seconds, on pause and at shutdown. It retains the writer lock
through the final flush. `test-capture.py` abruptly exits an isolated writer
after its first checkpoint and verifies video recovery without a normal
end-of-stream event. This is a process failure test. Actual durability
on power loss depends on the storage device and filesystem.

The free space check reserves the estimated size of the final MP4, at least
the current size of the source. It warns at 1 GiB remaining and ends capture
at 256 MiB remaining. The GTK library reports the reason for an automatic
stop and runs the same recovery step used after a crash. The microphone
follows available PulseAudio inputs without changing the system default.
If the microphone has no replacement after two seconds, video or a selected
system stream continues without it. A microphone-only meeting ends with a
warning. Re-enabling a disconnected microphone requires a user action.

For an offline packaging check, run `scripts/test-offline-import.py` under
the same isolated Xvfb/D-Bus wrapper as `test-package.py`, passing the AppImage
and a fixture model directory with GigaAM v4 and Silero 6.2. It queues the public
38-second fixture in a temporary store, shadows system FFmpeg with failing
executables and checks the text digest, 79 word starts, media copy and waveform.

When testing several Cargo profiles on the same host, `transcribe-cpp-sys`
can reuse an existing CMake install instead of rebuilding every CUDA kernel.
Set `TRANSCRIBE_DIR` for that command only. Check `lib/transcribe-link.json`
for version 0.6.0, static linkage and both `cuda` and `cpu` backends first.
The install must match the target, CUDA toolkit and GPU architecture. The
manifest determines which backends are linked when this override is used.

```sh
TRANSCRIBE_DIR=/path/to/matching/install cargo test --release --locked \
  --manifest-path native/linux/zvukopis/Cargo.toml --features cuda
```

### Library and settings

Press **Ctrl+O** for import, **Ctrl+Shift+R** for a meeting, **Ctrl+N** for a
new project, **Ctrl+K** for library search or **Ctrl+,** for settings.
**Ctrl+Shift+S** toggles the sidebar. The sidebar, sorting order and choice
of grid or list persist across launches. Under **Настройки → Медиатека** you
can open the library directory even before importing a recording. Under
**Настройки → Система** you can inspect delivery results for diagnostics and
usage separately, check the installed version and open the release list.
On DEB, AppImage and Flatpak, reopening the update check while a download is
running lets you pause, resume or cancel it. The automatic check setting
controls only the app's own checks. The system manages its own update policy.

On a fresh library, open **Модели** with **Ctrl+2** and select a speech model
such as GigaAM v4. The catalog offers Silero VAD 6.2 and 6.3 for voice activity
detection. If a verified file is already in the Hugging Face cache, choose
**Скопировать найденную модель**. Downloads continue after closing the catalog.
Reopen it to check progress or cancel a single download.
Downloads use pinned HTTPS revisions, temporary files and size/SHA-256 checks.
Previously installed, verified files in `Models/` can be used offline.
Create a project with **+**. Drop local audio and video files on the library
or use **Импорт**. The import dialog lets you select a project, a model,
speaker detection and a request for minutes. Whisper supports automatic
language detection and 14 language choices. **В черновики** saves your choices
even if you haven't installed the model yet. Open a draft, a failed job or
a cancelled import under **Очередь**. Use **Выбрать файл…** to relink a missing
source, then start recognition. The card menu can cancel one active or
waiting job without removing its source or interrupting the next job.

The import test runs on a dedicated 1400 × 880 Xvfb display at scale 1.
It needs Openbox, xdotool, FFmpeg and Python with PyGObject and GTK 3 for the
drag source. It drops three generated WAV files into the GTK 4 app, chooses
Polish for Whisper, saves drafts, relinks one missing file through the system
picker and checks that cancelling one waiting and one running job advances
the queue. The test also checks that progress belongs to the active recording
and is cleared after cancellation. A local stand-in for the speech worker
keeps job timing predictable.
The separate editor test uses the real worker and offline models. Add
`--shots /path/to/new/folder` to save screenshots using ImageMagick.

```sh
ZV_TEST_PRIVATE_DISPLAY=1 LC_ALL=C.UTF-8 GDK_SCALE=1 xvfb-run -a -s '-screen 0 1400x880x24 -nolisten tcp' \
  dbus-run-session -- python3 native/linux/scripts/test-imports.py \
  native/linux/zvukopis/target/release/zvukopis-linux
```

**Сетка** and **Список** use the same filters, sorting, selection and thumbnail
cache. Opening a recording replaces the library toolbar with the editor toolbar.
Use **Ctrl+F** to find phrases, **Ctrl+T** to edit the title, **Ctrl+R** to focus
the selected phrase, **Ctrl+Enter** to save it, **Ctrl+Z / Ctrl+Shift+Z** to
undo/redo saved changes and **Ctrl+E** to export. Esc discards a pending edit
before it can return to the library.

### Projects and recording actions

Use the menu beside a project or right-click its row to change its name or
color, or to remove it. Removing the project leaves all its recordings under
**Без проекта**. The menu on each card or list row offers **Название и проект…**
to move a recording, **Быстрый просмотр** to preview it, and **В новом окне**
to edit it while keeping the library open. Moving the editor between windows
retains the current player, draft and undo history.

Use **Сохранить MP4…** on a meeting card to save an independent file outside
the library. The checked temporary copy replaces the destination only after
the SHA-256 digest matches the index. Deleting a recording requires confirmation.
The app commits the index first, then removes its managed copy and waveform.
An imported original and exported copies remain outside that cleanup.

For an imported recording, **Оригинал и копия…** shows both paths, integrity
and sizes. Reducing the managed copy keeps the transcript and the original.
You can stop conversion while it is in progress. Moving the original to the
system Trash is a separate confirmed action. The app checks both files again
and refuses to move a changed or shared original or one with extra tracks.

Click a phrase match on a library card to preview the recording at its timestamp.
Quick preview supports transcript search, playback from a phrase and **Up / Down**
navigation through the filtered recordings. The folder button opens the file
location. The video expansion button switches to full screen. **Esc** returns
to the previous view.
Both players offer six speeds, from 0.5× to 2×, and video captions with **CC**.
The player saves speed and caption choices. Settings can also enable desktop
notifications when transcripts, minutes or chat replies are ready. In a
recording's chat, **Очистить…** asks for confirmation and removes just that
conversation while keeping the transcript and minutes.

After approval, meeting minutes and chat replies can finish in the background.
The card reports progress and new results. Stop either task from the card menu
or its button in the editor. Job identity includes the recording, request type
and generation, so a cancelled reply cannot overwrite a new one.

The regression below uses a private library, synthetic audio, the real preview
and approval dialogs and an offline assistant subprocess. It exercises preview,
detaching and reattaching, project actions, MP4 export, background completion,
cancellation and deletion. Pass `--shots /path/to/new/folder` to save screenshots.

```sh
ZV_TEST_PRIVATE_DISPLAY=1 LC_ALL=C.UTF-8 xvfb-run -a -s '-screen 0 1400x880x24 -nolisten tcp' \
  dbus-run-session -- python3 native/linux/scripts/test-library-actions.py \
  native/linux/zvukopis/target/release/zvukopis-linux
```

### Timeline editing

Click a phrase on the timeline to select it and seek. Drag either blue grip
on the active phrase to preview the new time down to the millisecond. Release
to save one edit, or press **Esc** during the drag to cancel. The grips stop
at adjacent phrases and preserve at least 120 ms of audio. For numeric input,
use **Монтаж → Изменить границы…**. Click a grip and press **Left / Right** to move
that edge by 50 ms. Zoom in to separate short phrases and drag the visible
area on the overview to change the time range. **Дорожки** reveals per-speaker
lanes. Edit the name beside a lane and press **Enter** to save.

Drag across phrase centres or **Shift+click** another phrase to select a
contiguous range in either direction. Use **Ctrl+click** to pick separate
phrases and **Заполнить пропуски** to include the intervening phrases before
merging. With focus on the timeline,
**Shift+Left/Right** adjusts the range. **Esc** clears it. Click
**Объединить (N)** or press **Enter**, then confirm the merge. The resulting
phrase keeps the first speaker. **Ctrl+Z** restores the original phrase IDs,
speakers, text and word timings.

The standalone GTK test uses a 20-second synthetic audio file and four
phrases in a fresh library. It requires Xvfb, Openbox, xdotool, D-Bus and
ImageMagick's `import` command to locate the rendered grips. Pass
`--shots /path/to/new-folder` to retain screenshots from the private display.
No recognition models are needed.

```sh
ZV_TEST_PRIVATE_DISPLAY=1 xvfb-run -a -s '-screen 0 1400x880x24 -nolisten tcp' \
  dbus-run-session -- python3 native/linux/scripts/test-timeline.py \
  native/linux/zvukopis/target/release/zvukopis-linux
```

### Speaker analysis and editor checks

For local speaker analysis, download **Модели → Дополнительно → Разделение
по спикерам**, open a processed recording, click **Разделить по спикерам**
and review the result before applying it. **Кто говорит** assigns a speaker
to the selected phrase. **Имя спикера** changes the label for the track.
Import can optionally split phrases by speaker using word timings. Running
analysis again in the editor preserves the phrase boundaries. Set the maximum
number of speakers (zero selects automatic detection), choose whether to keep
manual assignments, then play and select individual proposed changes.
**Спикеры → Разрешить авторазметку реплики** releases one manual assignment.
To compare several speakers, choose **Спикеры → Сравнить все голоса…**, select
clean samples at least two seconds long and check the proposed names before
saving. Manage saved samples from **Настройки → Медиатека → Знакомые голоса…**.
Use the [two-voice fixture](../tests/speaker_fixture.py) to check assignments.

The full editor test also requires the GigaAM v4 and Silero 6.2 models.

```sh
cargo build --locked --manifest-path native/linux/zvukopis/Cargo.toml
ZV_TEST_PRIVATE_DISPLAY=1 LC_ALL=C.UTF-8 xvfb-run -a -s '-screen 0 1400x880x24 -nolisten tcp' \
  dbus-run-session -- python3 native/linux/scripts/test-editor.py \
  native/linux/zvukopis/target/debug/zvukopis-linux /path/to/test/Models
```

The test uses `Fixtures/meeting.mp3`, creates a temporary library, and verifies
recognition during edits, Undo, application reactivation and open media
descriptors after ten editor cycles.

## Screen recording

`native/linux/scripts/record-demo.sh` records a library walkthrough on an isolated Xvfb display
with Openbox and FFmpeg. The caller must first prepare a synthetic demo
directory containing `zvukopis-linux`, `resources/`, `library/` and
`meeting-import.mp3`; the script never selects the normal media library.
Every step also writes a numbered checkpoint image for review.

`scripts/record-editor-demo.sh` records import, recognition, editing and export
when the supplied directory contains an `ISOLATED_DEMO`
marker, the application, resources, models and the public MP3. It requires
PyGObject/GTK 4 for Unicode paste. Each run gets its own library and export
under `run-*`. The script checks every change, undo/redo and TXT digest.
FFmpeg stops after at most 120 seconds even if the controlling session drops.

For the ASR example, see `core/ARCHITECTURE.md`. No audio, transcripts, meeting
names or file paths should be added to diagnostics.
