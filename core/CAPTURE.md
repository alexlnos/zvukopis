# Native build contract

All capture adapters produce local media only. The user initiates preview,
permission requests, start, pause, microphone mute, resume and finish. The
application never bypasses an OS privacy indicator or consent dialog.

```text
Native UI -> begin -> platform capture and mix -> MP4, MKV or PCM
          -> finish -> verified managed MP4 and wave.bin
          -> library commit -> ack -> remove recovery marker and inputs
```

## Windows

- `Windows.Graphics.Capture` with the system picker for monitor/window;
- WASAPI microphone capture and system loopback. The audio-only adapter
  writes interleaved 48 kHz s16le stereo to `capture.pcm` for recovery;
- The application owns the PCM and fragmented MP4 streams and requests a
  disk flush every three seconds. `writer.lock` prevents concurrent recovery.
  If a final MP4 fragment was torn, the worker copies only the complete prefix
  into a separate file, keeping the recorder's original until acknowledgment.
  A partial first fragment is insufficient. Such a session stays pending.
- Changed default endpoints can be reopened while the mixer keeps time.
  Only previously enabled sources are eligible. An unavailable endpoint
  gets ten seconds to return before an automatic stop.
- Media Foundation H.264/AAC encoding or the bundled local FFmpeg;
- the WinUI panel and system tray share the active recorder. For monitor
  capture, show the panel only after setting and reading back
  [WDA_EXCLUDEFROMCAPTURE](https://learn.microsoft.com/en-us/windows/win32/api/winuser/nf-winuser-setwindowdisplayaffinity).
  Keep the regular window available if this check fails.

## Linux

- xdg-desktop-portal `ScreenCast` with user-selected monitor/window;
- PipeWire streams for screen, `pulsesrc` on the default input and monitor
  through PulseAudio or pipewire-pulse;
- GStreamer playback and MP4/H.264/AAC output where supported, otherwise the
  bundled local FFmpeg;
- portal session tokens and PipeWire file descriptors remain in the adapter.
- Capture uses an unbuffered, streamable VP8/Opus Matroska intermediate,
  then converts to H.264/AAC. A background task issues fdatasync every
  three seconds and on pause. Shutdown joins that task before unlocking.
  A migrated microphone input is checked against PulseAudio source devices.
  Sink monitors are excluded from microphone fallback.
- For [ScreenCast](https://flatpak.github.io/xdg-desktop-portal/docs/doc-org.freedesktop.portal.ScreenCast.html)
  monitor sessions assume the floating controls can be visible in the output.
  Require a separate opt-in for monitors. The library must be able to show
  the current controls even on desktops without a tray.

Neither adapter writes raw microphone or meeting audio to logs. A stopped or
revoked stream ends the recording state and leaves any recoverable MP4 marked
for inspection. Preview frames live in memory and are not included in telemetry.

## Recording invariants

- Disk-space warnings start at about 1 GiB remaining and recording stops
  around 256 MiB. Desktop adapters first reserve space for the final media
  or repair copy. This is a forecast, so retain the inputs on I/O errors.
- The worker builds the waveform from a pipe in blocks of 16,000 samples.
  A four-hour recording no longer needs a 921.6 MB PCM file for that step.
  Speech inference has its own storage and memory requirements.
- Commit a recovery marker before opening the output writer.
- At most one active recording session per application.
- Hiding controls keeps the same session, sources, mute state and elapsed time.
- If no speech model is installed, allow saving and playback. A later
  transcription uses the managed media and the same recording ID.
- A pause defines one common timeline for video, system sound and microphone.
- Late buffers from before resume are dropped; missing sound becomes silence,
  never an invented signal.
- Verify file identity, checksum, stream layout and playback duration before
  marking a recovered recording ready.
- Library save and marker removal happen in that order. If the save fails,
  the next launch can recover the file exactly once.
