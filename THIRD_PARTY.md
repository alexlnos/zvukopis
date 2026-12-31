# Third-party components and demo material

The original Zvukopis code and branding are reserved by their owner. The components below have their own licenses. Speech model weights are downloaded separately, at the user's request.

## macOS

| Component | Use and notices |
| --- | --- |
| [transcribe.cpp 0.6.0](https://github.com/handy-computer/transcribe.cpp/releases/tag/v0.6.0) | Metal-accelerated speech runtime. [MIT license](Resources/Transcribe-LICENSE.txt). The app bundle also contains the framework's ggml, miniz and [Silero VAD](Resources/Silero-LICENSE.txt) notices. |
| [FluidAudio 0.18.8](https://github.com/FluidInference/FluidAudio/tree/v0.18.8) | Speaker diarization. [Apache-2.0](https://github.com/FluidInference/FluidAudio/blob/v0.18.8/LICENSE). The bundle includes the upstream [fastcluster and VBx notices](https://github.com/FluidInference/FluidAudio/tree/v0.18.8/ThirdPartyLicenses). |
| [FFmpeg 9.1](https://ffmpeg.org/releases/ffmpeg-9.1.tar.xz) | `ffmpeg` and `ffprobe` run as separate, replaceable executables. This build uses LGPL options and disables networking. The bundle includes `FFmpeg-LICENSE.txt`. The [build script](Scripts/build-media.sh) specifies the complete configuration and verifies the unmodified upstream source archive. The [corresponding FFmpeg source](https://github.com/alexlnos/zvukopis/releases/download/v0.4.0/ffmpeg-9.1.tar.xz) ships alongside the app. |

The packaged notices are under `Звукопись.app/Contents/Resources/`. To rebuild the media tools, run `bash Scripts/build-media.sh` from a clean checkout on Apple Silicon. The tools are produced in `.build/media-9.1/bin/`. Use `bash Scripts/package.sh release` to assemble and locally sign an app with the resulting tools.

## Linux and Windows

The native apps use the [shared Rust core](core/ARCHITECTURE.md), [transcribe.cpp](Resources/Transcribe-LICENSE.txt) and [speakrs](https://crates.io/crates/speakrs/0.8.1). Dependency versions are recorded in [core/Cargo.lock](core/Cargo.lock) and [the Linux lockfile](native/linux/zvukopis/Cargo.lock).

### Linux x86-64

The [packaging script](native/linux/scripts/package.py) collects Rust notices under `licenses`. The DEB uses distribution packages for FFmpeg, GTK, GStreamer and other dependencies. The AppImage and Flatpak include media tools from Ubuntu 24.04, including FFmpeg and FFprobe 6.1.1-3ubuntu5. This FFmpeg build enables GPL components. The Flatpak uses the Freedesktop Platform 25.08 runtime.

- [Ubuntu FFmpeg source, packaging and build instructions](https://github.com/alexlnos/zvukopis/releases/download/v0.4.0/ffmpeg-6.1.1-3ubuntu5-sources.tar.xz)
- [AppImage dependency inventory](https://github.com/alexlnos/zvukopis/releases/download/v0.4.0/ubuntu-sources.md), [source versions and links](https://github.com/alexlnos/zvukopis/releases/download/v0.4.0/ubuntu-sources.tsv) and [copyright notices and file hashes](https://github.com/alexlnos/zvukopis/releases/download/v0.4.0/ubuntu-copyrights.tar.gz)
- [AppImage type-2 runtime](https://github.com/AppImage/type2-runtime). The build checks its SHA-256 before packaging.

### Windows x64 preview

The [WinUI project](native/windows/Zvukopis.csproj) uses the Windows App SDK, .NET 10, ScreenRecorderLib 7.0.1 and NAudio 2.2.1. The installer includes the Visual C++ runtime. FFmpeg and FFprobe are separate executables from the [FFmpeg-Builds win64 LGPL build](https://github.com/FFmpeg-Builds/FFmpeg-Builds/releases/tag/autobuild-2026-12-26-12-40). The [download script](native/windows/scripts/install-ffmpeg.ps1) pins the ZIP digest.

- [Windows notices](native/windows/installer/THIRD-PARTY.txt) and [license files for Windows and Rust dependencies](https://github.com/alexlnos/zvukopis/releases/download/v0.4.0/windows-notices.zip)
- [FFmpeg revision 97bfcd7fe3 and Windows build scripts](https://github.com/alexlnos/zvukopis/releases/download/v0.4.0/ffmpeg-n9.1-63-g97bfcd7fe3-win64-lgpl-sources.tar.xz)

## Model downloads

- [GigaAM](https://github.com/salute-developers/GigaAM) and [Whisper](https://github.com/openai/whisper) weights are distributed in GGUF format through [Handy](https://huggingface.co/handy-computer). See [Models.swift](Sources/ZvukCore/Models.swift) for the selected repositories, revisions, filenames and integrity checks. Consult the applicable upstream model cards before use.
- [Silero VAD](https://github.com/snakers4/silero-vad) provides speech activity detection. The 6.3 weights are converted locally from a pinned upstream archive.
- Speaker separation uses the [FluidInference Core ML conversion](https://huggingface.co/FluidInference/speaker-diarization-coreml) of [pyannote Community-1](https://huggingface.co/pyannote/speaker-diarization-community-1). See the [model attribution notice](https://huggingface.co/FluidInference/speaker-diarization-coreml/blob/main/NOTICE.md) and upstream model terms.

The Linux and Windows speaker engines use [the pinned speakrs CPU assets](https://huggingface.co/avencera/speakrs-models/tree/67f963b6a1d94fcd4678948237b3cc8bd69bf1d8). [File sizes and digests](core/zvuk-core/src/speakers.rs) are verified during installation.

## Demo material

- [Meeting photograph](https://images.unsplash.com/photo-1517245386807-bb43f82c33c4) via [Unsplash](https://unsplash.com/license), used as the still frame in the example video.
- `Fixtures/demo-call.jpg` shows a fictional video call for debug screenshots. The example uses [Lucide icons](Fixtures/Lucide-LICENSE.txt) and four portraits under the [Unsplash license](https://unsplash.com/license): [top left](https://images.unsplash.com/photo-1573496359142-b8d87734a5a2), [top right](https://images.unsplash.com/photo-1556157382-97eda2d62296), [bottom left](https://images.unsplash.com/photo-1507537297725-24a1c029d3ca), [bottom right](https://images.unsplash.com/photo-1573497019940-1c28c88b4f3e).
- The Russian demo conversation is synthetic. The names, meeting content, example progress and responses in the screenshots are illustrative.
- The OpenAI and Anthropic clients are optional integrations. Their APIs, command-line software and accounts are subject to the providers' own terms. No API keys, account credentials or CLI executables are supplied.
