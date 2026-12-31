# Cross-platform architecture

The current native macOS application remains working while the shared core is
introduced. Nothing in this directory publishes a release or changes a user's
existing library.

## Boundary

`zvuk-core` owns deterministic product behavior:

- version-compatible `Library.json` models and atomic persistence;
- transcript editing, speaker tracks and undo-compatible transformations;
- speech windows, token alignment and speaker attribution;
- TXT/SRT/WebVTT/JSON export;
- assistant previews, bounded chunks and evidence validation;
- media inspection/transcoding policy and recording clock/mixing rules;
- job states, model verification and validation of local inputs.

Native shells own OS behavior:

| | macOS | Windows | Linux |
| --- | --- | --- | --- |
| UI | SwiftUI + AppKit (existing) | WinUI 3 / C# | GTK 4 + libadwaita |
| Capture | ScreenCaptureKit + AVFoundation | Windows.Graphics.Capture + WASAPI | PipeWire + xdg-desktop-portal |
| Playback | AVFoundation | MediaPlayer | GStreamer |
| Credentials | Keychain | Windows Credential Locker / DPAPI | Secret Service |
| Updates | signed ZIP manifest | NSIS setup, manual install for the unsigned preview | signed DEB, AppImage and Flatpak manifests |
| Diagnostics | MetricKit + local measurements | Windows Error Reporting + local measurements | crash handler + local measurements |

`zvuk-ffi` exposes opaque handles and UTF-8 JSON over a C ABI. The shells
publish the new document on their UI threads after a background save succeeds.
A sidecar lock protects the revision check and atomic replacement. Conflicts
require reloading the library. The index preserves unknown JSON fields.
Sources are local file URLs on disk; legacy paths are accepted.

`zvuk_transcript_edit` returns a transcript object in `value`; `zvuk_export`
returns a string. Free each allocated result exactly once with
`zvuk_string_free`. Rust release builds support `catch_unwind`. To regenerate
and check the C header from `core/`:

```sh
ZVUK_GENERATE_HEADER=1 cargo check --locked -p zvuk-ffi --features asr
clang -std=c17 -pedantic-errors -fsyntax-only -x c zvuk-ffi/include/zvuk_core.h
go run fixtures/generate.go -check
```

## Full-product implementation order

1. Core compatibility fixtures, Rust/C ABI and headless native-shell smoke tests.
2. Import/queue, local media, GigaAM/Whisper, Pyannote-compatible diarization,
   editor, playback and export on Linux/Windows.
3. Native screen/window/audio recording, pause/resume and recovery on both OSes.
4. Assistant providers, native secret storage, chat/history, models/settings,
   diagnostics and privacy-preserving telemetry.
5. Signed updates, installers, accessibility/localization checks and complete
   cross-platform regression runs. macOS moves individual services to the shared
   core only after differential tests pass.

A visible shell without a working adapter is not considered a completed feature.

## Speech engines

`transcribe.cpp` 0.6.0 already exposes a C/Rust API and supports CPU, CUDA and
Vulkan. Keep the pinned GGUF model IDs and SHA-256 checks used by macOS. Linux
can use CUDA on the RTX 3080; Windows supports CPU and Vulkan.

The `asr` feature implements memory-mapped 16 kHz mono PCM, optional Silero VAD,
the same energy fallback and packing windows as macOS, model/session reuse and
token-level phrase alignment. `cuda` and `vulkan` imply `asr`. The local
`zvuk-core/build.rs` supplies the CUDA transitive libraries omitted from the
0.6.0 static-link manifest; CPU/Vulkan builds do not acquire that dependency.

For C#/native shells, `zvuk_recognize_file(source, model_path, language, model)`
runs the same blocking file recognizer on a worker thread. Both paths must name
existing local regular files, and `ffmpeg` must be available on `PATH`.
`language` may be empty. `model` is one of the stable `SpeechModel` IDs shared
with `Library.json` and the model UI: `gigaam-v4-e2e-rnnt`,
`gigaam-v3-e2e-rnnt`, `whisper-small` or `whisper-large-v3-turbo`.

Build `zvuk-ffi` with `asr`, `cuda` or `vulkan`; these features select the
corresponding `zvuk-core` backend. Without `asr`, the symbol remains available
but returns the standard `Unsupported` error. The owned UTF-8 result is
`{"ok":true,"value":<Transcript>}` on success and
`{"ok":false,"error":...}` for invalid input, recognition errors or caught
panics, including null input pointers. Every non-null returned pointer must be
released with `zvuk_string_free` from the same library, not the shell's
allocator. Input strings are borrowed only for the call. The FFI adds no media,
path or transcript logging.

`zvuk_process_file(source, model_path, language, model, root, id)` additionally
creates the managed media copy and waveform only after successful recognition,
verifies source/copy SHA-256 values and returns `ProcessedFile`. Its JSON uses
the same `fileCreated` and reference-date representation as `Library.json`;
the shell applies the result on its UI thread, serializing and syncing on a
background writer. If the index was not committed before shutdown, replay
reuses a managed file only when its digest still matches. The blocking call
belongs on the platform's single import worker.

The regression example is local-only and does not send media or transcripts to
monitoring:

```sh
cargo run -p zvuk-core --example recognize --features cuda -- <audio> <model.gguf>
```

When a supported Silero GGUF is next to the speech model it is used
automatically. The public meeting fixture produces the same 11 text phrases and
phrase boundaries on macOS, Linux/CPU and Linux/CUDA. Two word-start timestamps
currently differ by 40 ms on both Linux backends; no exact-token equality is
claimed. Diarization remains a separate quality-validation task.

For a differential run, set `ZV_TEST_TRANSCRIPT` when running the macOS
`GigaAMTests/testGigaAM4WithInstalledSilero` test, save the Rust example stdout,
then run:

```sh
python3 core/tools/compare_transcripts.py <macos.json> <rust-output.txt>
```

The comparison prints counts and numeric deltas, not transcript content.

`speakrs` 0.8.1 is the opt-in native CPU diarization backend for the Linux
and Windows editors (`diarization-cpu`, Rust 1.96+). Only the explicit
model installer downloads the [nine CPU assets](https://huggingface.co/avencera/speakrs-models/tree/67f963b6a1d94fcd4678948237b3cc8bd69bf1d8).
They are derived from Pyannote Community-1, segmentation and WeSpeaker.
The model publisher's [provenance and terms](https://huggingface.co/avencera/speakrs-models/blob/67f963b6a1d94fcd4678948237b3cc8bd69bf1d8/README.md)
apply. No weights are bundled. Verify upstream distribution and attribution
requirements before shipping an installer.

The catalog validates size and SHA-256 for each file. A clean package is
staged in a private directory and renamed only after complete verification.
The offline engine uses `from_dir` with network features disabled, checks
the managed copy's digest and shares the ASR memory-mapped PCM decoder.
`speakers::analyze` / `zvuk_speakers` return a proposal, never write the
library, and do not modify text or timestamps. A phrase receives the voice
with the most overlapping speech; silent spans remain unassigned. Manual
assignments take precedence. A separate user confirmation commits the
assignment through the editor's existing history. There is no automatic
analysis during import or assumption of parity with FluidAudio.

## Validation

- The same synthetic library round-trips in Swift and Rust. Rust preserves
  unknown JSON fields, including extension data on individual phrases.
- Transcript and export expected values are shared across all platforms.
- FFmpeg accepts only local files and explicit file/pipe protocols.
- Saving preserves the last valid index on failure. Recording and cloud
  assistant actions require user confirmation. History is scoped by recording,
  provider, masking and transcript digest.
- Use an SSH jump host for remote development. Keep VNC on localhost and use
  a dedicated temporary transfer directory separate from the virtual disk.

No real cloud request, release publication or production-library migration is
part of ordinary tests.
