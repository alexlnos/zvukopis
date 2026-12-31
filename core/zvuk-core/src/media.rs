//! Restricted local FFmpeg boundary. No protocol other than file/pipe is
//! allowed and every output path is selected by the application, not media.
use crate::{CoreError, Result};
use serde::Deserialize;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

pub const EXTENSIONS: &[&str] = &[
    "mp3", "m4a", "wav", "aac", "flac", "ogg", "opus", "mp4", "mov", "mkv", "webm", "avi",
];
pub(crate) const FORMATS: &str = "mov,mp4,m4a,3gp,3g2,mj2,mp3,wav,aac,flac,ogg,matroska,webm,avi";

pub(crate) fn media_command(path: &Path) -> Command {
    let mut command = Command::new(path);
    command.stdin(Stdio::null()).stderr(Stdio::piped());
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        // CREATE_NO_WINDOW: background decoding must not steal WinUI focus.
        command.creation_flags(0x08000000);
    }
    command
}

#[derive(Clone, Debug)]
pub struct MediaTools {
    pub ffmpeg: PathBuf,
    pub ffprobe: PathBuf,
}
impl Default for MediaTools {
    fn default() -> Self {
        Self {
            ffmpeg: "ffmpeg".into(),
            ffprobe: "ffprobe".into(),
        }
    }
}
impl MediaTools {
    pub fn bundled(directory: &Path) -> Self {
        Self {
            ffmpeg: directory.join(tool("ffmpeg")),
            ffprobe: directory.join(tool("ffprobe")),
        }
    }
    pub fn probe(&self, path: &Path) -> Result<Probe> {
        let probe = self.probe_capture(path)?;
        if probe.audio().is_none() {
            return Err(CoreError::InvalidArgument("invalid media or missing audio"));
        }
        Ok(probe)
    }
    pub(crate) fn probe_capture(&self, path: &Path) -> Result<Probe> {
        let output=media_command(&self.ffprobe).args(["-v","error","-protocol_whitelist","file,pipe","-format_whitelist",FORMATS,
            "-show_entries","format=duration,format_name:format_tags=major_brand:stream=index,codec_type,codec_name,codec_tag_string,profile,pix_fmt,width,height,channels,bit_rate:stream_disposition=attached_pic","-of","json"])
            .arg(path).output()?;
        if !output.status.success() {
            return Err(CoreError::MediaTool(output.status.code().unwrap_or(-1)));
        }
        let probe: Probe = serde_json::from_slice(&output.stdout)?;
        if !probe.seconds().is_finite() || probe.seconds() <= 0.0 {
            return Err(CoreError::InvalidArgument("invalid media or missing audio"));
        }
        Ok(probe)
    }
    pub fn extract_pcm(&self, source: &Path, destination: &Path) -> Result<()> {
        let output = media_command(&self.ffmpeg)
            .args([
                "-v",
                "error",
                "-nostdin",
                "-protocol_whitelist",
                "file,pipe",
                "-format_whitelist",
                FORMATS,
                "-i",
            ])
            .arg(source)
            .args([
                "-map", "0:a:0", "-ar", "16000", "-ac", "1", "-f", "f32le", "-y",
            ])
            .arg(destination)
            .output()?;
        if output.status.success() {
            Ok(())
        } else {
            Err(CoreError::MediaTool(output.status.code().unwrap_or(-1)))
        }
    }

    /// Finalizing a recording only needs the waveform. Stream the decoded
    /// samples so a long recording can be saved on a nearly full volume.
    #[cfg(feature = "asr")]
    pub(crate) fn capture_wave(&self, source: &Path) -> Result<(u64, Vec<u8>)> {
        let mut child = media_command(&self.ffmpeg)
            .args([
                "-nostdin",
                "-v",
                "error",
                "-xerror",
                "-protocol_whitelist",
                "file,pipe",
                "-format_whitelist",
                "mov,mp4,m4a,3gp,3g2,mj2",
                "-i",
            ])
            .arg(source)
            .args([
                "-map", "0:a:0", "-ar", "16000", "-ac", "1", "-f", "f32le", "pipe:1",
            ])
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()?;
        let wave = read_capture_wave(child.stdout.take().expect("piped ffmpeg output"));
        let status = child.wait()?;
        if !status.success() {
            return Err(CoreError::MediaTool(status.code().unwrap_or(-1)));
        }
        wave
    }
}

#[cfg(feature = "asr")]
fn read_capture_wave(mut reader: impl std::io::Read) -> Result<(u64, Vec<u8>)> {
    use std::io::Read;
    // One second is exactly 50 bins of 320 samples. A short pipe read is
    // not a partial bin, so fill the block unless we reach the actual EOF.
    const BYTES: usize = 16_000 * 4;
    let mut block = Vec::with_capacity(BYTES);
    let mut samples = Vec::with_capacity(BYTES / 4);
    let mut peaks = Vec::new();
    let mut total = 0_u64;
    loop {
        block.clear();
        reader.by_ref().take(BYTES as u64).read_to_end(&mut block)?;
        if block.is_empty() {
            break;
        }
        let (frames, tail) = block.as_chunks::<4>();
        if !tail.is_empty() {
            return Err(CoreError::InvalidArgument("unaligned PCM data"));
        }
        samples.clear();
        samples.extend(frames.iter().copied().map(f32::from_le_bytes));
        total += samples.len() as u64;
        peaks.extend(crate::asr::peaks(&samples));
    }
    if total < 160 {
        return Err(CoreError::InvalidArgument(
            "recording has no speech samples",
        ));
    }
    Ok((total, peaks))
}
#[cfg(windows)]
fn tool(name: &str) -> String {
    format!("{name}.exe")
}
#[cfg(not(windows))]
fn tool(name: &str) -> String {
    name.into()
}

#[derive(Clone, Debug, Deserialize)]
pub struct Probe {
    pub format: Format,
    pub streams: Vec<Stream>,
}
#[derive(Clone, Debug, Deserialize)]
pub struct Format {
    pub duration: Option<String>,
    pub format_name: Option<String>,
    pub tags: Option<Tags>,
}
#[derive(Clone, Debug, Deserialize)]
pub struct Tags {
    pub major_brand: Option<String>,
}
#[derive(Clone, Debug, Deserialize)]
pub struct Stream {
    pub index: usize,
    pub codec_type: String,
    pub codec_name: Option<String>,
    pub codec_tag_string: Option<String>,
    pub profile: Option<String>,
    pub pix_fmt: Option<String>,
    pub bit_rate: Option<String>,
    pub width: Option<usize>,
    pub height: Option<usize>,
    pub channels: Option<usize>,
    pub disposition: Option<std::collections::HashMap<String, usize>>,
}
impl Probe {
    pub fn is_standard_mp4(&self) -> bool {
        self.format
            .format_name
            .as_deref()
            .is_some_and(|f| f.split(',').any(|n| n == "mp4"))
            && matches!(
                self.format
                    .tags
                    .as_ref()
                    .and_then(|t| t.major_brand.as_deref()),
                Some("isom" | "iso2" | "iso4" | "iso5" | "iso6" | "mp41" | "mp42" | "avc1")
            )
            && !self.extra_tracks()
            && !self
                .streams
                .iter()
                .any(|s| s.disposition.as_ref().and_then(|d| d.get("attached_pic")) == Some(&1))
            && self.audio().is_some_and(|s| {
                s.codec_name.as_deref() == Some("aac")
                    && s.codec_tag_string.as_deref() == Some("mp4a")
                    && s.profile.as_deref() == Some("LC")
                    && matches!(s.channels, Some(1..=2))
            })
            && self.video().is_none_or(|s| {
                s.codec_name.as_deref() == Some("h264")
                    && s.codec_tag_string.as_deref() == Some("avc1")
                    && matches!(s.pix_fmt.as_deref(), Some("yuv420p" | "yuvj420p"))
                    && matches!(s.width, Some(1..=1920))
                    && matches!(s.height, Some(1..=1080))
            })
    }
    pub fn seconds(&self) -> f64 {
        self.format
            .duration
            .as_deref()
            .and_then(|s| s.parse().ok())
            .unwrap_or(0.0)
    }
    pub fn audio(&self) -> Option<&Stream> {
        self.streams.iter().find(|s| s.codec_type == "audio")
    }
    pub fn video(&self) -> Option<&Stream> {
        self.streams.iter().find(|s| {
            s.codec_type == "video"
                && s.disposition
                    .as_ref()
                    .and_then(|d| d.get("attached_pic"))
                    .copied()
                    != Some(1)
        })
    }
    pub fn extra_tracks(&self) -> bool {
        self.streams
            .iter()
            .filter(|s| s.codec_type == "audio")
            .count()
            > 1
            || self
                .streams
                .iter()
                .filter(|s| {
                    s.codec_type == "video"
                        && s.disposition
                            .as_ref()
                            .and_then(|d| d.get("attached_pic"))
                            .copied()
                            != Some(1)
                })
                .count()
                > 1
            || self.streams.iter().any(|s| s.codec_type == "subtitle")
    }
}
#[derive(Clone, Copy, Debug)]
pub struct Rates {
    pub audio: usize,
    pub video: usize,
    pub ceiling: usize,
}
impl Rates {
    pub fn new(
        bytes: u64,
        seconds: f64,
        channels: usize,
        width: Option<usize>,
        height: Option<usize>,
    ) -> Self {
        let input = bytes as f64 * 0.008 / seconds;
        let stereo = channels > 1;
        let has_video = width.is_some();
        let maximum_audio: f64 = if has_video {
            if stereo { 96.0 } else { 64.0 }
        } else if stereo {
            128.0
        } else {
            80.0
        };
        let desired = if has_video { input * 0.24 } else { input * 0.9 };
        let minimum_audio: f64 = if stereo { 56.0 } else { 32.0 };
        let audio = maximum_audio.min(minimum_audio.max(desired)).round() as usize;
        let pixels =
            1920.min(width.unwrap_or(1920).max(1)) * 1080.min(height.unwrap_or(1080).max(1));
        let ceiling = 3000.min(250.max(pixels / 650));
        let video = if has_video {
            (ceiling as f64)
                .min(96.0f64.max(input * 0.9 - audio as f64))
                .round() as usize
        } else {
            0
        };
        Self {
            audio,
            video,
            ceiling,
        }
    }
}

/// Cross-platform recording timeline. Native capture supplies monotonic host
/// timestamps and consumes one 48 kHz mono stream; no samples are invented.
#[derive(Clone, Debug)]
pub struct MeetingClock {
    pub anchor: f64,
    pub accumulated: f64,
    pub paused: bool,
}
impl MeetingClock {
    pub fn new(host: f64) -> Self {
        Self {
            anchor: host,
            accumulated: 0.0,
            paused: false,
        }
    }
    pub fn elapsed(&self, host: f64) -> f64 {
        self.accumulated
            + if self.paused {
                0.0
            } else {
                (host - self.anchor).max(0.0)
            }
    }
    pub fn position(&self, host: f64) -> Option<f64> {
        (!self.paused && host >= self.anchor && host.is_finite()).then(|| self.elapsed(host))
    }
    pub fn pause(&mut self, value: bool, host: f64) {
        if self.paused == value {
            return;
        }
        self.accumulated = self.elapsed(host);
        self.anchor = host;
        self.paused = value;
    }
}
#[derive(Clone, Debug)]
pub struct MeetingMixer {
    ring: Vec<f32>,
    position: usize,
}
impl Default for MeetingMixer {
    fn default() -> Self {
        Self {
            ring: vec![0.0; 6 * 48000],
            position: 0,
        }
    }
}
impl MeetingMixer {
    pub fn add(&mut self, samples: &[f32], start: usize) {
        let first = self.position.saturating_sub(start);
        let last = samples
            .len()
            .min((self.position + self.ring.len()).saturating_sub(start));
        let capacity = self.ring.len();
        if first < last {
            for i in first..last {
                self.ring[(start + i) % capacity] += samples[i];
            }
        }
    }
    pub fn take(&mut self, count: usize) -> Vec<f32> {
        let mut result = vec![0.0; count];
        for (i, value) in result.iter_mut().enumerate() {
            let slot = (self.position + i) % self.ring.len();
            *value = self.ring[slot].clamp(-1.0, 1.0);
            self.ring[slot] = 0.0;
        }
        self.position += count;
        result
    }
    pub fn truncate(&mut self, end: usize) {
        let start = self.position.max(end);
        let capacity = self.ring.len();
        if start < self.position + capacity {
            for i in start..self.position + capacity {
                self.ring[i % capacity] = 0.0;
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    #[cfg(feature = "asr")]
    fn streaming_wave_preserves_partial_bins_and_rejects_torn_samples() {
        let samples = (0..32679)
            .map(|i| (i % 317) as f32 / -317.)
            .collect::<Vec<_>>();
        let mut raw = samples
            .iter()
            .flat_map(|s| s.to_le_bytes())
            .collect::<Vec<_>>();
        let (count, wave) = read_capture_wave(&raw[..]).unwrap();
        assert_eq!(count as usize, samples.len());
        assert_eq!(wave, crate::asr::peaks(&samples));
        raw.pop();
        assert!(read_capture_wave(&raw[..]).is_err());
        assert!(read_capture_wave(&[][..]).is_err());
    }
    #[test]
    fn mp4_requires_brand_and_compatible_tracks() {
        let mut probe: Probe = serde_json::from_value(serde_json::json!({
            "format":{"format_name":"mov,mp4,m4a,3gp,3g2,mj2","tags":{"major_brand":"qt  "}},
            "streams":[{"index":0,"codec_type":"audio","codec_name":"pcm_s16le","channels":2}]
        }))
        .unwrap();
        assert!(!probe.is_standard_mp4());
        probe.format.tags.as_mut().unwrap().major_brand = Some("isom".into());
        assert!(!probe.is_standard_mp4());
        let audio = &mut probe.streams[0];
        audio.codec_name = Some("aac".into());
        audio.profile = Some("LC".into());
        audio.codec_tag_string = Some("mp4a".into());
        assert!(probe.is_standard_mp4());
        probe.streams.push(probe.streams[0].clone());
        assert!(!probe.is_standard_mp4());
    }
    #[test]
    fn paused_clock_discards_late_input() {
        let mut c = MeetingClock::new(1.0);
        assert_eq!(c.position(2.0), Some(1.0));
        c.pause(true, 2.0);
        assert_eq!(c.position(2.1), None);
        c.pause(false, 3.0);
        assert_eq!(c.position(2.5), None);
        assert_eq!(c.position(3.5), Some(1.5));
    }
    #[test]
    fn mixer_clips_and_clears() {
        let mut m = MeetingMixer::default();
        m.add(&[0.8, 0.8], 0);
        m.add(&[0.8, -0.4], 0);
        assert_eq!(m.take(3), [1.0, 0.4, 0.0]);
    }
}
