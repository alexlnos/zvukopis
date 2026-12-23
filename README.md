<p align="center">
  <img src="Resources/AppIcon.png" alt="Zvukopis" width="88">
</p>

<h1 align="center">Zvukopis · Звукопись</h1>

<p align="center">
  Record a meeting, transcribe it on your Mac, and jump from a decision back to the moment someone said it.
</p>

<p align="center">
  <strong>macOS 14+</strong> &nbsp;·&nbsp; Apple Silicon (M1 or newer) &nbsp;·&nbsp; Russian interface
</p>

<p align="center">
  <a href="https://github.com/alexlnos/zvukopis/releases/latest"><strong>Download for Mac</strong></a>
  &nbsp;·&nbsp; <a href="#app-updates">Updates</a>
  &nbsp;·&nbsp; <a href="#record-a-meeting">Recording</a>
  &nbsp;·&nbsp; <a href="#edit-the-transcript">Editor</a>
  &nbsp;·&nbsp; <a href="#meeting-minutes-and-chat">Minutes &amp; chat</a>
  &nbsp;·&nbsp; <a href="#build-from-source">Build from source</a>
</p>

![A meeting open in Zvukopis: video on the left, a synchronized transcript on the right, and three color-coded speaker tracks below](Screenshots/editor.png)

Zvukopis is a native Mac app for meetings, interviews and lectures. You can record a display, a window or just audio, or bring in an existing file. Once you install a speech model, transcription, speaker identification, editing, search and export work offline.

**Audio and video stay on your Mac.** Meeting minutes and chat are optional cloud features. Each request has a text preview, a named provider and an explicit Send button.

The screenshots below use a short fictional meeting. English captions explain the Russian controls. Click any screenshot to see it at full size.

## Get started

1. Download the `Zvukopis-…-arm64.zip` app archive from [Releases](https://github.com/alexlnos/zvukopis/releases/latest), unzip it and move **Звукопись.app** to `~/Applications` or `/Applications`. If you're upgrading manually, quit the previous version with `⌘Q` first.
2. Open **Модели** (Models) with `⌘2`. Choose **GigaAM v4** for Russian and English, or a **Whisper** model for multilingual recordings. Model weights download separately. You can record a meeting before installing a speech model.
3. Choose **Записать встречу** (Record meeting) or **Импорт** (Import). For a quick tour, import the [short Russian demo](Fixtures/meeting.mp3).

> **Distribution:** The arm64 build is ad hoc signed and has not been notarized by Apple. macOS may warn or block the first launch. Review the [build instructions](#build-from-source) if you prefer to compile it locally. The release includes SHA-256 checksums.

## App updates

The in-app updater is available from **0.2.1**. Version **0.2.2** adds reliable progress reporting for downloads from GitHub. If you're on 0.2.0 or earlier, install the current ZIP once. After that, Zvukopis checks the latest stable GitHub release at startup and every six hours while it runs.

Open **Обновления** (Updates) near the bottom of the sidebar, or choose **Звукопись → Проверить обновления…** from the app menu. The panel shows transfer progress and the last check time. You can cancel a download, check manually or disable automatic checks and downloads.

| Download in the background | Decide when to restart |
| --- | --- |
| ![Update panel with downloaded bytes and percent complete](Screenshots/updates-download.png) | ![A verified download with Later and Install and restart buttons](Screenshots/updates-ready.png) |

Closing the panel keeps the transfer running. When it finishes, a banner offers **Установить…** (Install) or **Позже** (Later). A deferred download remains available in the sidebar. **Установить и перезапустить** is the only action that installs the update. Finish recording, transcription, model downloads and assistant requests before restarting.

<details>
<summary>See the update notice in the library</summary>

![A new version is ready, with actions in the library and the version in the sidebar](Screenshots/updates-notice.png)

These screenshots show a simulated update from 0.2.1 to 0.2.2 for illustration.

</details>

The app verifies an Ed25519-signed release description, the ZIP's SHA-256 digest, bundle identity, version, CPU architecture and code signature. Installation uses a writable Applications folder and can restore the previous app if launch fails. The updater leaves recordings, models and the library index in place. If the Mac requires administrator privileges, use the manual ZIP installation.

## Record a meeting

Press `⇧⌘R` in Zvukopis or click the waveform icon in the macOS menu bar. Choose a source, name the meeting, select a project, then click **Начать запись** (Start recording). Let participants know and obtain any required consent first.

| Record a display | Record one window |
| --- | --- |
| ![Choose a monitor and enable system audio, microphone, overlay, transcription and speaker detection](Screenshots/record-display.png) | ![Select a specific meeting window from the list in dark mode](Screenshots/record-window.png) |
| Pick a monitor. Zvukopis excludes its own windows and floating controls from the video. | Pick **Окно** (Window), list the available windows and choose one. Other tabs in the same app may contribute audio. |

| Audio only | Start from the menu bar |
| --- | --- |
| ![Microphone-only setup with system sound disabled](Screenshots/record-audio.png) | ![Menu bar panel before recording, with the floating panel switch](Screenshots/record-menu-idle.png) |
| **Только звук** saves an audio-only MP4. For a voice memo, turn off **Системный звук** (System audio). | Open the setup panel from any app. The floating controls are optional and Zvukopis remembers your preference. |

### During the call

Drag the floating panel by its timer. The waveform shows the mixed audio level. Use the microphone, pause and stop buttons without opening the editor. Click the chevron to hide the panel.

| Recording | Paused |
| --- | --- |
| ![Floating timer, audio level, mic, pause, stop and hide controls](Screenshots/record-overlay.png) | ![A paused recording with a frozen timer and a resume button](Screenshots/record-overlay-paused.png) |
| ![Menu bar controls while recording](Screenshots/record-menu.png) | ![Menu bar controls while paused with the overlay hidden](Screenshots/record-menu-paused.png) |

The menu bar timer stays available when the main window is closed. Use **Панель поверх окон** to bring the overlay back. **Пауза** cuts the paused interval from the saved timeline; macOS may still show its capture indicators. Muting the microphone here only changes what Zvukopis records. Use your call app's mute control to mute yourself for other participants.

### Stop, save and transcribe

Choose **Завершить** (Finish) to save the MP4 in the project. Video uses H.264 at up to 1920 × 1080 and 30 fps. System sound and the microphone mix into one AAC track. Use headphones to reduce echo when recording both.

| Saved in the library | Keep a separate file |
| --- | --- |
| ![Play the meeting and choose whether to transcribe it later](Screenshots/record-saved.png) | ![Meeting file with preview, size, duration, Show in Finder and Save MP4](Screenshots/record-file.png) |
| With **Расшифровать после остановки** enabled, the local queue starts automatically if a model and audible input are available. You can also choose **Расшифровать…** later. | **Файл встречи → Сохранить MP4…** saves another copy. A recording made in the app has one library file. Deleting its library entry removes that file. |

<details>
<summary>Where to find the timer in the library</summary>

![The recording timer appears in the sidebar and toolbar while you browse projects](Screenshots/record-library.png)

The timer opens the same recording controls. Closing the window leaves the recording running. Quitting with `⌘Q` asks whether to save the meeting and exit.

</details>

### macOS permissions

| What you capture | Access macOS may request |
| --- | --- |
| A display, a window or system audio | Screen & System Audio Recording, called Screen Recording on some versions |
| Your voice | Microphone |
| Microphone only, with video and system sound off | Microphone only |

If access was denied, open **System Settings → Privacy & Security**, enable Zvukopis for the relevant source, and relaunch if macOS requests it. A new ad hoc build may require fresh permission. The camera is never requested. Protected content may appear blank.

## Choose local models

![The model catalog with local copies, downloads, language support and approximate memory requirements](Screenshots/models.png)

| Model | Use it for |
| --- | --- |
| GigaAM v4 E2E RNNT Q8 | Russian and English speech with word timing when available |
| GigaAM v3 Q8 | Russian speech |
| Whisper Small / Large v3 Turbo | Multilingual transcription and language selection |
| Pyannote Community-1 via FluidAudio | Optional speaker separation and local voice matching |
| Silero VAD 6.3 / 6.2 | Optional speech detection to reduce silence and refine segment boundaries |

Click **Скачать** to download a model, **Использовать** to reuse a compatible cached copy, or the folder icon to choose supported local weights. More than one download can run at once.

<details>
<summary>Model downloads: parallel progress, cancellation and dark mode</summary>

| Two downloads | One download cancelled |
| --- | --- |
| ![Two model downloads in a compact window](Screenshots/downloads-compact.png) | ![The remaining download continues independently](Screenshots/downloads-cancel.png) |

![Parallel downloads in the dark model catalog](Screenshots/downloads-dark.png)

</details>

## Import and organize recordings

Drop files into the window or use `⌘O`. Supported inputs include **MP3, M4A, WAV, AAC, FLAC, OGG, Opus, MP4, MOV, MKV, WebM and AVI**. Decoding depends on the streams inside each file.

| Import settings | Speaker count |
| --- | --- |
| ![Choose a project, speech model, language and optional minutes when importing](Screenshots/import-sheet.png) | ![The speaker separation option and participant count selector](Screenshots/import-speakers.png) |
| Pick the project, language and speech model. Save a draft or start transcription. | Select the expected number of people if you know it. You can correct the result in the editor. |

![The local library organized into projects, with the recording duration, status and date](Screenshots/library.png)

Use `⌘1` to return to all recordings. Search by title or by words inside a transcript. Open a search result to play from the matching phrase.

<details>
<summary>Projects, search results and the compact library</summary>

| Search inside a meeting | Move a recording |
| --- | --- |
| ![Search results with a matching phrase and timestamp](Screenshots/library-search.png) | ![Edit a recording title and select a project](Screenshots/record-project.png) |

![Compact library with a long project label and the date under the status](Screenshots/library-compact.png)

</details>

<details>
<summary>How imported media is stored</summary>

Zvukopis transcribes the original audio and creates a playable local MP4. The library keeps one primary audio stream and, where available, one video stream. Review the result before moving any original to Trash. The app checks file identity, checksums, playback and duration and requires a separate confirmation. Extra tracks can prevent removal.

| Verify a copy | Update a legacy copy |
| --- | --- |
| ![Compare the original file and the MP4 in the library](Screenshots/copy.png) | ![An older library copy with the option to try a smaller MP4](Screenshots/copy-legacy.png) |

A smaller replacement is accepted only after validation. Existing media is left alone until you ask for a replacement.

</details>

## Edit the transcript

![Dark editor with the active phrase highlighted and the playhead positioned on the corresponding speaker lane](Screenshots/editor-dark.png)

Click a timestamp to listen. The transcript follows playback until you scroll away. Use the pencil to correct a phrase, its speaker menu to change the author, or the timeline to drag a boundary. Split and merge phrases without cutting the media. Edits save locally.

| Shortcut | Action |
| --- | --- |
| `Space` | Play or pause |
| `⌘F` | Find text in the recording |
| `←` / `→` | Seek five seconds with the timeline focused |
| `Tab`, then `←` / `→` | Focus a phrase boundary and move it in 50 ms steps |
| `⌘Z` | Undo the last transcript edit in this editor session |
| `⌘E` | Preview and export the transcript |

<details>
<summary>Editing in a smaller window</summary>

![The editor fitted into a compact window with a long meeting title](Screenshots/editor-compact.png)

</details>

### Correct speaker tracks

Open **Спикеры** (Speakers) to compare speaking time and phrase counts. Play a sample before assigning a name. If one person appears on two tracks, choose **Объединить…** (Merge), review the name and confirm.

| Review each speaker | Merge duplicate tracks |
| --- | --- |
| ![The speaker list with durations, phrase counts and playback controls](Screenshots/speakers.png) | ![Confirm which speaker name to keep after merging tracks](Screenshots/merge-speakers.png) |

<details>
<summary>Unassigned speech, the merged track and undo</summary>

![Unknown voices are listed separately, including in the compact editor](Screenshots/speakers-compact.png)

| After merging | After undo |
| --- | --- |
| ![One speaker lane after merging](Screenshots/speakers-after.png) | ![The original two speaker lanes restored](Screenshots/speakers-undo.png) |

</details>

### Reanalyze speakers or recognize a familiar voice

Run **Разметить заново** against the saved media to revisit speaker assignments. This keeps the transcript and timing. Review proposed changes before applying them. Manual assignments are protected by default.

| Run a new analysis | Review the proposed labels |
| --- | --- |
| ![Options for a new local speaker analysis](Screenshots/reanalyze.png) | ![Preview speaker changes next to the original phrases](Screenshots/speaker-preview.png) |

The optional **Знакомые голоса** (Known voices) library stores names and voice features locally. Only enroll someone with their consent. Matching suggests a name; you decide which assignments to accept.

<details>
<summary>Voice profiles: create, inspect and apply a match</summary>

| Start with an empty library | Choose samples and confirm consent |
| --- | --- |
| ![Empty voice library](Screenshots/voices-empty.png) | ![Voice enrollment with selected example phrases and consent](Screenshots/voice-enrollment.png) |
| **Manage saved profiles** | **Review a proposed match** |
| ![Local voice profiles with rename and removal actions](Screenshots/voices.png) | ![A suggested name awaiting confirmation](Screenshots/voice-matches.png) |

</details>

## Meeting minutes and chat

For a summary, decisions and action items, open **Протокол** (Minutes). For a specific question, open **Чат** (Chat). Both use the transcript from the current recording. You can use your own **OpenAI API** or **Anthropic API** key, a signed-in **Codex CLI**, or **Claude Code** with an Anthropic API key. Provider access, models and charges depend on your account.

![Check the transcript, replace speaker labels, choose a model and reasoning level, then send to the named provider](Screenshots/minutes-masked.png)

1. Pick a provider, model and reasoning level. The app remembers model settings per connection.
2. Review the exact meeting text. **Заменить подписи** replaces speaker labels with numbers. Names inside spoken sentences, questions and previous replies can still appear.
3. Click **Отправить в OpenAI** or **Отправить в Anthropic**. The import option only opens this preview. Switching tabs or signing in never submits the transcript.
4. Continue editing another meeting or close the window. Background work appears in **Очередь** (Queue). Choose **Остановить** to cancel.

| Read the minutes | Ask a follow-up |
| --- | --- |
| ![A decision, its explanation and two playable references to the original words](Screenshots/minutes-evidence.png) | ![A question answered with clickable timestamps from the meeting](Screenshots/chat.png) |
| Jump to source phrases under decisions and tasks. | Ask “When did we agree to show the designs?” and play the cited passages. |

The app checks that a citation points to a real phrase from the submitted section. Listen to that phrase to verify the model's interpretation. An older protocol is retained if regeneration fails.

<details>
<summary>Preview options: names, compact layout and chat context</summary>

| Original names | Remembered label setting |
| --- | --- |
| ![Preview with speaker names retained](Screenshots/minutes-names.png) | ![Reopened preview in dark mode with the same setting](Screenshots/minutes-reopened.png) |
| **Compact model picker** | **Start a conversation** |
| ![A narrower preview with the connection menu](Screenshots/minutes-compact.png) | ![An empty chat with example questions](Screenshots/chat-empty.png) |

![Preview the new question and earlier exchanges alongside the numbered transcript](Screenshots/chat-preview.png)

Press `⌘Return` to preview a question. Up to three recent exchanges can supply context when the provider, speaker-label setting and transcript match. Long exchanges may be shortened. Clear a chat with **Очистить…**. Chat history stays out of transcript exports.

</details>

<details>
<summary>Background progress, switching tabs and returning to a finished result</summary>

| Progress by section | Keep working in another tab |
| --- | --- |
| ![Elapsed time, completed sections and an example public progress summary](Screenshots/assistant-progress.png) | ![Chat remains accessible during minutes generation](Screenshots/assistant-away.png) |
| **Find the request in the queue** | **Return to the same running request** |
| ![A background minutes request with its section number](Screenshots/assistant-queue.png) | ![Reopened recording showing the same timer and progress](Screenshots/assistant-resumed.png) |

![A checkmark in the library indicates that the minutes are ready](Screenshots/assistant-ready.png)

Long transcripts are processed in sections and combined on the Mac. Providers that supply a public reasoning summary may show one during generation. These temporary updates are not saved. Changing the source text during a request prevents a stale result from replacing the current one. Quitting the app ends active requests after confirmation.

</details>

## Export

Open **Экспорт** with `⌘E`. Copy the preview or save **TXT**, **SRT**, **WebVTT** or **JSON**. Choose speaker labels and timestamps, or remove common Russian filler words from the exported copy. Subtitle timing is always included.

![Transcript export with format tabs, speaker and timestamp switches, a preview and Save button](Screenshots/export.png)

## Privacy and storage

- Your library lives in `~/Library/Application Support/ru.zvukopis.mac/`. Quit the app and back up that entire folder to preserve media, transcripts, projects, minutes, chat history, models and voice profiles.
- Capture, speech recognition, speaker analysis, playback and export run locally. Model downloads contact their respective hosts. Automatic updates contact GitHub for release metadata and the app ZIP. No meeting data or credentials are included in those requests. There is no Zvukopis account or server-side library.
- Optional cloud requests include the displayed text and task instructions. Direct API keys are stored in macOS Keychain. Codex manages its own sign-in. Review your provider's retention and billing terms before sending sensitive text.
- Closing a window keeps the app running in the menu bar. Quitting stops background work. Local transcription can resume from the queue on relaunch. Cloud requests are never retried automatically.

## Troubleshooting

<details>
<summary>Import failed or the file moved</summary>

| Locate the failed item | Choose a replacement file |
| --- | --- |
| ![The queue shows a failed import and a retry action](Screenshots/library-failed.png) | ![The import panel explains how to select the file again](Screenshots/import-failed.png) |

Wait until the original recording has finished writing or syncing. Choose **Повторить…** (Retry) and **Выбрать файл…** (Choose file) if its location changed.

</details>

<details>
<summary>Provider sign-in, unavailable models or network errors</summary>

| Sign in again | Check network access |
| --- | --- |
| ![Codex rejected a saved sign-in; the preview offers a new login](Screenshots/minutes-rejected.png) | ![The provider is unreachable; the transcript remains available](Screenshots/minutes-offline.png) |

![The sign-in recovery action also fits the compact view](Screenshots/minutes-rejected-compact.png)

A saved CLI sign-in can expire. Choose **Войти в Codex…** or use `codex login`, refresh the status and send again. For an invalid API key, save a replacement. If a model or reasoning level is unavailable, refresh the catalog or choose **Авто**. Review the failed section before retrying: the provider may already have received earlier sections.

</details>

## Build from source

Use an Apple Silicon Mac with Xcode and a Swift 6.2 or newer toolchain. The first build needs internet access for the pinned Swift packages and FFmpeg sources. The packaging script builds the two media tools with networking disabled, bundles the speech runtime, signs the app locally and creates a ZIP.

```sh
git clone https://github.com/alexlnos/zvukopis.git
cd zvukopis
bash Scripts/package.sh release
codesign --verify --deep --strict "dist/Звукопись.app"
open "dist/Звукопись.app"
```

### Tests and demo screens

```sh
xcrun swift-format lint --strict --recursive Sources Tests Package.swift Scripts/sign-update.swift
ZV_TEST_TOOL_DIR="$PWD/dist/Звукопись.app/Contents/MacOS" swift test -j 6
```

For the full input-format suite, install a separate `ffmpeg` with x264, Opus, VP9 and MP3 encoding support. Speech and speaker tests that depend on local weights or external reference clips skip when those fixtures are absent.

```sh
bash Scripts/fixtures.sh
ZV_TEST_MEDIA="$PWD/.build/fixtures" \
  ZV_TEST_TOOL_DIR="$PWD/dist/Звукопись.app/Contents/MacOS" swift test -j 6
```

`ZV_LAYOUT_QA=1 bash Scripts/captures.sh` renders the native views in an isolated debug library. It needs the external `ffmpeg` and an installed GigaAM model. Install the speaker model for the additional voice screens. Recorder tests use generated audio and video buffers; they do not record your desktop or microphone. The gallery uses demonstration data for recording activity, speaker assignments, downloads, provider replies and errors.

### Publishing a signed update

Regular source builds do not need a signing key. Official releases use a private Ed25519 key kept outside this repository. The matching public key is pinned in `Resources/Info.plist`. Back up the private key securely: generating a new one will not update the trust anchor in installed apps.

1. Increment both the three-part `CFBundleShortVersionString` and the numeric `CFBundleVersion`.
2. On the release Mac run `ZV_SIGN_UPDATE=1 bash Scripts/package.sh release`. The signing tool requires the matching private key and refuses to overwrite an existing key.
3. Run `ZV_TEST_SIGNED_RELEASE="$PWD/dist" ZV_TEST_TOOL_DIR="$PWD/dist/Звукопись.app/Contents/MacOS" swift test --filter UpdateTests` to exercise signature checks, an isolated bundle swap and rollback.
4. Publish a stable GitHub release tagged `vX.Y.Z` with `Zvukopis-X.Y.Z-arm64.zip`, `Zvukopis-update.json`, checksums and the corresponding FFmpeg source archive. Mark it latest after uploading the assets. The updater reads `https://github.com/alexlnos/zvukopis/releases/latest/download/Zvukopis-update.json`.

Forks should set their own repository URL in `Sources/UpdateKit/Release.swift` and use their own key pair before distribution. `swift Scripts/sign-update.swift --create-key` creates a new private key in the current user's Application Support directory and prints only its public key.

## Components and rights

See [third-party notices](THIRD_PARTY.md) for the speech engine, models, media tools and demo assets. No open-source license is granted for the original Zvukopis code or branding. The included third-party components retain their own terms.
