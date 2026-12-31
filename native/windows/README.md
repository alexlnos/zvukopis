# Zvukopis for Windows · preview

The [0.4.0 installer](https://github.com/alexlnos/zvukopis/releases/download/v0.4.0/Zvukopis-0.4.0-windows-x64.exe) was tested on Windows 11 x64. It includes the runtime and media tools. This preview has no Authenticode signature or signed Windows update feed.

Native WinUI 3 / C# interface over the Rust C ABI. No Electron, WebView or HTML
UI is used. The recording toolbar, editor, assistants, settings and update
dialogs use WinUI controls. `zvuk-worker.exe` handles cancellable jobs and
is delivered with `zvuk_ffi.dll`.

## Development VM

For an isolated QEMU/KVM test, `scripts/start-dev-vm.sh` starts a guest with TPM CRB,
Secure Boot firmware and localhost-only VNC. After Windows is installed, use:

```sh
VM_INSTALLED=1 ./scripts/start-dev-vm.sh
```

Use official Windows installation media. The build environment uses a
local test account, .NET 10, Rust and MSVC Build Tools. VNC listens on localhost.
The emulated HDA output uses a silent backend. Keep the disk, firmware and
TPM directory private. Never serve that directory over HTTP.

## Build and run

Place the checkout in `C:\dev` with `core`, `native`, `Resources` and `Fixtures`
at the top level. `scripts/install-ffmpeg.ps1` downloads the FFmpeg 9.1 LGPL
archive from `autobuild-2026-12-26-12-40`,
checks its SHA-256 and installs `ffmpeg.exe`/`ffprobe.exe` into `C:\dev\tools`.
`scripts/build-core.ps1 -Asr` configures the MSVC developer environment and
builds `zvuk-ffi` with local recognition. `scripts/dev-build.ps1` builds WinUI in
Release/x64. Add `-Clean` to remove `obj/bin` after changing XAML.

For a separate experimental GPU build, use `scripts/build-core.ps1 -Vulkan`
with an x64 Vulkan SDK. The script checks `VULKAN_SDK` for the compiler and
import library before cleaning. The Vulkan feature enables recognition and
requests the Vulkan backend. Run CoreSmoke on the target GPU with its native
driver, then rebuild with `-Asr` before creating the CPU installer. The
QEMU Windows test machine only verifies the CPU package.

`run-demo.ps1` copies the Rust `zvuk_ffi.dll`, adds the verified FFmpeg tools to
`PATH`, sets `DOTNET_ROOT=C:\dotnet` and opens the synthetic `C:\dev\demo`
library. Use `-Library C:\dev\asr-demo` for an isolated recognition test and
`-NoWait` to leave PowerShell available during that test. The development trace
is opt-in through `ZVUKOPIS_TRACE`, contains only stages/error types/counts and
is never sent to a server.

For a first-run test, point `-Library` at a new test folder. Open **Модели**
and install GigaAM v4 and Silero VAD 6.2 via the built-in Windows `curl.exe`.
Downloads use the shared Rust catalog, immutable HTTPS revisions and verified
SHA-256 digests. Further recognition works offline. Use **Создать проект**
before selecting one or more local files to import into that project.
For a decode failure, replace the damaged file at its original path and
choose **Повторить** on the error card in **Очередь**.

The editor has its own search (**Ctrl+F**), playback controls, a waveform for
audio and speaker assignment per phrase. Download **Разделение по спикерам**
in **Модели → Дополнительно**, then choose **Разделить по спикерам** in a
processed recording. This explicit action runs offline on the CPU. Review
the number of tracks before applying. **Кто говорит** assigns the current
phrase to a track; **Имя спикера** renames the whole track. Rebuild the Rust
DLL and WinUI together with Rust 1.96+; the editor runs analysis via the worker.

### Timeline and video

Click a segment on the waveform to select a phrase and seek. Drag the highlighted
left or right edge to adjust the timing. The header shows millisecond precision
while dragging. Releasing commits one edit. Esc cancels the drag. Numeric entry
is still available under **Действия → Изменить границы…**.

Drag from the middle of one phrase to another, or Shift-click the last phrase.
With the transcript list focused, press Shift+↑ or Shift+↓ to extend the range.
Choose **Объединить** and confirm to keep the earliest speaker. Esc clears
the selection. A single undo restores the entire range, including word timings.

Video shares the audio player's seek and playback buttons below the frame.
Volume and full-window mode are above the video. Full-window playback uses
the system transport controls. Esc returns to the editor.

### Recording controls

The WinUI panel and notification-area menu operate on the active recorder.
Drag the left side of the panel to move it. The chevron and Alt+F4 on the panel
hide it. Reopen it from the tray or restore the main window from the taskbar.
When capturing a display, the panel must pass the display-affinity check before
its first frame. Verify this by comparing a desktop screenshot with a frame from
the resulting file at the same time. Check both sides of a pause and test with
the panel hidden.

Saving without a speech model leaves a playable meeting in the library. After
selecting a model, reopen the meeting and choose **Расшифровать**. The console
test checks that the queue refers to the managed file and rejects a duplicate
request. Check the editor refresh and media digest on the test machine as well.

### Recording safety

The recording session owns a seekable output stream for fragmented MP4 or
48 kHz stereo PCM. A background timer flushes pending writes to disk every
three seconds. Recovery still depends on the last complete fragment emitted
by Media Foundation and the storage device honoring flushes. The worker
checks the pending marker and the library commit before removing the source.

Space checks reserve 24,000 bytes per second for converting PCM to AAC or
the current MP4 size to recover a damaged fragment tail. At 1 GiB remaining
above that reserve the app warns in the controls and notification area.
At 256 MiB it stops, or blocks a new recording. Write errors stop the
recording and retain recoverable files.

Only sources selected in the dialog follow Windows default devices.
The PCM mixer reopens a displaced WASAPI endpoint independently of the
other source. For screen recording, an empty endpoint ID selects the
default-device reconnect path in ScreenRecorderLib 7.0.1. Switching keeps
the mute state. If Windows has no microphone replacement for ten seconds,
video or a selected system stream can continue without the microphone.
A microphone-only meeting ends. Test unplugging a headset during recording and while
muted on a physical machine with a second input. Check the notification,
playback before and after switching and the absence of microphone audio
between mute and unmute.

### Packaging

Run from a VS 2022 developer PowerShell with .NET 10, Rust, the x64 MSVC
redistributable and NSIS 3 on PATH. First run `scripts/build-core.ps1 -Asr`
and `scripts/install-ffmpeg.ps1`. Use a new destination for each run:

```powershell
.\scripts\package.ps1 -Output C:\dev\TestPackage -LocalTest
```

`-LocalTest` builds an unsigned installer for isolated tests. For a release,
omit that switch and provide `-Thumbprint` for an existing Authenticode
certificate in the user store. `signtool` signs and verifies the two Rust
binaries, WinUI executable and final installer. `-StageOnly` prepares the
payload without invoking NSIS. The installer uses `%LOCALAPPDATA%\Programs\Zvukopis`;
the default library is its sibling under `%LOCALAPPDATA%\Zvukopis`.
Setup checks the running-app mutex and keeps the previous version in
`previous` during replacement. Uninstall leaves the library intact.

### In-app Windows updates

The installed app checks the signed manifest and the asset in the Rust worker.
After consent it holds the package open without write/delete sharing while the
worker verifies the target, build, version, length and SHA-256 again. The
confirmed path must match the locked file. Only a managed installation in
`%LOCALAPPDATA%\Programs\Zvukopis\app` can hand off to Setup.
Active recordings, pending recognition, open editors, assistant jobs and
library operations block restart.

Setup signals readiness, waits for the window to close and then waits for the
old application process to exit. It stages the new files on the same volume,
keeps the current build in `previous` and starts the replacement. The
application acknowledges startup once it has opened the library, activated
the main window and dispatched a UI callback. If launch fails or the process
exits before acknowledging startup, Setup switches back and launches the
previous build. It keeps the old registration until successful activation.
It never forcibly terminates a running app. A hung process must exit before
Setup can restore files. A crash after readiness is outside this startup test.
The standalone installer retains its normal interactive installation flow.

### Isolated installation tests

Run `.\scripts\test-publish.ps1 -Publish C:\dev\TestPackage\publish` on an
interactive test desktop. It verifies actual activation and normal exit
using a temporary empty library and a PATH without the .NET SDK or FFmpeg.
`scripts/test-installer.ps1 -Installer PATH -SHA256 SHA256 -IsolatedVM`
requires a dedicated empty test account. It runs unattended install, launch,
reinstall, launch and removal with a sentinel in the data directory.
Supply `-PreviousInstaller OLD_PATH -PreviousSHA256 OLD_DIGEST` to start from a
different verified package, test rollback and reapply the upgrade. The test
checks the active DLL after each switch and launches each installed version.
Add `-CheckUpdate` with `makensis` available to test the in-app handoff.
The test rejects missing consent, waits for a simulated client to exit, checks
a real WinUI restart, then exercises automatic recovery using a tiny disposable
package that exits before it can signal readiness. It checks the restored DLL,
version registration and unchanged library, settings and model. The test
packages have local hashes and do not exercise a live signed release feed.

If NSIS runs on Linux, build the failure fixture there using a fresh path.

```sh
bash scripts/build-startup-failure.sh /tmp/zv-test-early-exit.exe
```

Transfer the fixture to the test VM and add `-FailedInstaller PATH` and
`-FailedSHA256 DIGEST` to the `-CheckUpdate` command. Never distribute the
fixture or run it separately on a machine with an existing install.
Use `-CheckCleanDesktop` in a separate Windows test VM without development tools
to include the damaged-library screen and UI Automation checks.

## Integration test

After building the release DLL, run from `C:\dev` with GigaAM v4 Q8_0 and
Silero 6.2 F32 installed in the test models directory:

```powershell
$env:PATH = "C:\dev\tools;C:\dotnet;$env:PATH"
dotnet run --project native\windows\tests\CoreSmoke.csproj -c Release -- C:\dev\Fixtures\meeting.mp3 C:\dev\asr-demo\Models
```

The test creates a temporary library, uses the real queue and Rust DLL, checks
11 phrases against the Linux text digest, all 22 boundaries (20 ms tolerance),
79 word starts (40 ms tolerance), file identities, edit history, stale writes
and all four exports. TXT must match the Linux control byte for byte.
It also saves, filters, edits and reopens 10,000 synthetic records in a
separate temporary library, checking the same filter used by WinUI.
A child test process exits with an open PCM writer after a periodic flush.
The parent checks recovery, commit and cleanup. Disk limits and endpoint
changes use simulated values, with no access to audio hardware.
`CopyToOutputDirectory="Always"` refreshes the test DLL even if a previous
test binary has a newer filesystem timestamp.

### Projects, copies and background work

CoreSmoke also runs `LibraryParityChecks.cs`. It creates an isolated meeting
with the real FFmpeg worker and tests project edits, moves, unassignment,
reopening, deletion and preservation of the external original. The copy test
checks SHA-256, cancellation, a failed validation, protection of an existing
destination and rejection of paths inside the library. Simulated assistant
replies exercise independent minutes and chat jobs, late replies following
cancellation, changes to the transcript and the queue filter. No provider
or API credentials are needed for this test.

For a manual UI pass in a disposable library, use the following steps.

1. Right-click a project or open its menu next to the sort button. Change
   the label and colour. Use a card's ellipsis to move it between projects,
   then remove the destination project. Check **Без проекта** after reopening.
2. Search for a phrase and choose **Быстрый просмотр**. Play the recording,
   then choose **В новом окне**. Verify the position, edit the title and
   check that the gallery updates while this editor is still open.
3. Open **Файл встречи…** on a recording made in the app. Use **Сохранить MP4…**
   outside the library. Compare the copy with the library digest and check
   that cancelling another save leaves both files intact.
4. With an approved test provider and synthetic text, confirm the exact
   request in the editor. Return to **Очередь** before it finishes. Stop
   the job from the card menu. A completed job has a status on its card
   until the corresponding assistant view is opened.

### Import and library regression checks

`ImportChecks.cs` runs in CoreSmoke with the same local ASR weights and
sample MP3. It builds a disposable WAV outside the library, restores a draft,
replaces a missing input, cancels the live ASR process and retries the same
recording ID. A separate queue test cancels only the middle of three items.
The conversion test checks the two original hashes, a smaller managed MP4,
preserved phrase IDs and cleanup of the old managed copy. The automated
test simulates cancellation immediately before the system Recycle Bin call.
All originals used by these checks are temporary fixtures.

For a Windows UI pass, drag a local audio or video file into the gallery.
Choose **В черновики** and reopen the card from **Очередь**. Whisper offers
automatic detection and fourteen explicit languages. Test the model catalog,
file replacement, per-record cancellation and retry. **Облачный протокол**
opens the review dialog when the transcript is ready and opened. Only an
explicit send after checking the messages can contact a provider.

The **Оригинал и копия…** action compares both files before offering choices.
The conversion keeps the previous copy until the new library index is saved.
Only verified external originals on fixed local NTFS volumes are eligible
for **В Корзину…**. Reparse points, shared files, missing or changed files
and originals with additional tracks are excluded. Windows must support a
temporary recovery hard link. The shell must report an item in the Recycle
Bin before the app releases that link. A failed recycle restores the original
name when possible and preserves the recovery link if a different file
occupies that name.

Check **Очистить чат…** on a disposable conversation. The transcript and
minutes must survive reopening. In **Настройки** select a playback speed,
video captions or completion notifications, then relaunch. Video uses a
timed text track including in full-window mode. Operating system notification
permission is required. Notification content omits filenames and transcript
text.

### Windows layout and editing checks

Run `scripts/test-layout.ps1 -Publish <application-directory>` in Windows
PowerShell on the interactive test desktop. The script creates two private
libraries with synthetic text and no media. It checks the grid in Russian,
the list in English and both editors using UI Automation. Each view is
resized to 1040 × 700, 800 × 560 and 720 × 510 logical pixels. It checks
the size, bounds and separation of visible controls at the current display
DPI. Repeat at another Windows scale to test another DPI. The script
does not change display settings or open recording devices.

With a working tray icon, the close button hides the main window. Use
**Ctrl+Q** or the tray menu to quit. For deployments that need the close
button to exit, set `ZVUKOPIS_EXIT_ON_CLOSE=1` in the application environment.
This keeps the normal checks for active work and unsaved changes.

CoreSmoke also runs `ScreenChecks.cs` using a private model cache. This
checks saved layout and language preferences, model discovery, delivery
statuses, switching the playback guard on and off, matching a phrase,
editing boundaries and the rules for accepting speaker assignments.
For a manual pass, select two nonadjacent phrases with the checkboxes
or Ctrl+click on the timeline. Choose **Выбрать пропущенные** before
merging. Select an edge, then use the left and right arrow keys to move
it by 50 ms within the neighbouring boundaries. Drag the overview frame
to move the visible interval and its edges to zoom.

In **Разделить по спикерам**, try both the automatic count and a fixed
limit. Compare the proposed changes by listening to their samples.
Individual changes can be approved when the track list stays the same.
Use **Знакомые голоса** in the app menu to manage profiles without
opening a recording. Enrolment requires consent and at least one selected
sample of two seconds or longer. Suggested names are never applied
without explicit selection.

During whole-output audio capture, the app pauses and detaches its own
players. Its notifications are silent during that time. Check that a
detached editor stays silent even with a media key and remains paused
when capture stops. This check covers playback by this application.
Other applications can still generate sounds on the captured output.

### Playback regression

On the dedicated VM display started by `open-vm-display.sh`, use the light
theme, the default blue accent and 100% scaling. Open the test project
containing just the 38-second MP3 and the 15-second MP4. Keep the viewer
active. Run this on the Ubuntu host with Pillow, ImageMagick, `xprop`
and `xdotool` installed:

```sh
DISPLAY=:98 ZV_TEST_PRIVATE_DISPLAY=1 python3 native/windows/scripts/test-playback-x11.py
```

The script alternates between the two cards, selects the second phrase,
checks that the native progress slider moves, pauses and returns to the
gallery ten times. It stops on an unexpected screen and keeps frames in
memory. This tests navigation and playback position; the VM has no speakers.
When the two-voice fixture precedes the MP3 and the video is in column 3,
pass `--video-column 3`.

The gallery uses `ListView` and virtualized `ItemsWrapGrid`. Do not replace it
with `GridView` or the typed `x:DataType`/`x:Bind` template without retesting a
clean build: that path triggered the silent `XamlCompiler` failure in this
environment. `Gallery.ItemTemplate` is also assigned explicitly in code.

`record-demo-x11.sh` records the implemented workflow through VNC. The Unicode
search terms are loaded from the UTF-16 demo files through the native `clip.exe`,
so the test does not depend on the guest keyboard layout.

No real user media library is used by these scripts.
