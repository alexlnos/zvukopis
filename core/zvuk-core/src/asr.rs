//! Local ASR backend. PCM enters in memory; model and transcript text never
//! go to the monitoring service. Native shells call these blocking functions
//! on a worker thread.
#[cfg(feature = "asr")]
use crate::{CoreError, FileIdentity, MediaInfo, Phrase, Result, SpeechModel, Storage, Transcript};
#[cfg(feature = "asr")]
use std::ops::Range;
#[cfg(feature = "asr")]
use std::path::Path;
#[cfg(feature = "asr")]
use transcribe_cpp::{
    Backend, Model, ModelOptions, RunOptions, Session, TimestampKind, VadOptions,
};

impl SpeechModel {
    pub(crate) fn spec(self) -> Option<(u64, &'static str)> {
        Some(match self {
            Self::GigaAm4 => (
                255_076_352,
                "debd6179b9948beba5c60c0944285e577f732610dd50dee1233884e4b46e3e29",
            ),
            Self::GigaAm3 => (
                273_724_832,
                "78d63b47723b7f8d78c6113a6ef983b5a86e2a86f6c273e1f5cb6967b1c4467a",
            ),
            Self::WhisperSmall => (
                492_888_480,
                "bef65e1ac9d012269453243243aac0d0f67792693ba6c99b584a124e0ee326fc",
            ),
            Self::WhisperTurbo => (
                1_625_935_488,
                "c8506ddfa3d4eb9279170d722a75422db00dbdbd7618531bbb81926e0598eb8f",
            ),
            Self::Silero62 => (
                1_241_056,
                "0d871a800c420fdd5d1b17a3aea4296d1c39608f0ff4a9295eb76457eb1c88e6",
            ),
            Self::Silero63 => (
                1_241_056,
                "fdee313431edd90d805464aa54ebbdcea751b6ba0f161511f318bda17c6c535c",
            ),
            Self::Voices => return None,
        })
    }

    pub fn verify(self, path: &Path) -> Result<()> {
        let (size, hash) = self.spec().ok_or(CoreError::InvalidModel)?;
        if std::fs::metadata(path)?.len() != size || Storage::checksum(path)? != hash {
            return Err(CoreError::InvalidModel);
        }
        Ok(())
    }
}

#[cfg(feature = "asr")]
pub fn recognize(
    samples: &[f32],
    model_path: &Path,
    language: &str,
    gigaam: bool,
) -> Result<Transcript> {
    recognize_with_vad(samples, model_path, language, gigaam, None)
}

/// Run the same VAD/window/alignment pipeline as the native macOS engine.
/// The speech model and its session are reused for every window.
#[cfg(feature = "asr")]
pub fn recognize_with_vad(
    samples: &[f32],
    model_path: &Path,
    language: &str,
    gigaam: bool,
    vad_path: Option<&Path>,
) -> Result<Transcript> {
    let candidates = if gigaam {
        [SpeechModel::GigaAm4, SpeechModel::GigaAm3]
    } else {
        [SpeechModel::WhisperSmall, SpeechModel::WhisperTurbo]
    };
    if !candidates.into_iter().any(|m| m.verify(model_path).is_ok()) {
        return Err(CoreError::InvalidModel);
    }
    if let Some(path) = vad_path
        && ![SpeechModel::Silero63, SpeechModel::Silero62]
            .into_iter()
            .any(|m| m.verify(path).is_ok())
    {
        return Err(CoreError::InvalidModel);
    }
    run_verified(samples, model_path, language, gigaam, vad_path, |_| {})
        .map(|(transcript, _)| transcript)
}

fn run_verified(
    samples: &[f32],
    model_path: &Path,
    language: &str,
    gigaam: bool,
    vad_path: Option<&Path>,
    mut progress: impl FnMut(f64),
) -> Result<(Transcript, Vec<u8>)> {
    if samples.len() < 160 {
        return Err(CoreError::InvalidArgument(
            "recording has no speech samples",
        ));
    }
    transcribe_cpp::disable_logging();
    let wave = peaks(samples);
    let mut windows = match vad_path {
        Some(path) => detect(samples, path, gigaam)?,
        None => energy_windows(&wave, samples.len(), gigaam),
    };
    if gigaam {
        windows = crate::timing::windows(&windows, samples.len(), &wave);
    }
    if windows.is_empty() {
        return Err(CoreError::InvalidArgument("speech not detected"));
    }

    let backend = if cfg!(feature = "cuda") {
        Backend::Cuda
    } else if cfg!(feature = "vulkan") {
        Backend::Vulkan
    } else {
        Backend::Cpu
    };
    let options = ModelOptions {
        backend,
        ..Default::default()
    };
    let model = Model::load_with(model_path, &options)
        .map_err(|error| CoreError::Recognition(error.to_string()))?;
    let mut session = model
        .session()
        .map_err(|error| CoreError::Recognition(error.to_string()))?;
    let mut phrases = Vec::new();
    let mut people = Vec::new();
    let total: usize = windows.iter().map(|w| w.len()).sum();
    let mut completed = 0;
    progress(0.15);
    for window in windows {
        let output = run_window(&mut session, &samples[window.clone()], language, gigaam)?;
        completed += window.len();
        progress(0.15 + 0.75 * completed as f64 / total.max(1) as f64);
        phrases.extend(convert_output(output, window, gigaam, &mut people));
    }
    if phrases.is_empty() {
        return Err(CoreError::InvalidArgument("speech not detected"));
    }
    Ok((
        crate::timing::finish_transcript(&mut phrases, &people, &[]),
        wave,
    ))
}

#[cfg(feature = "asr")]
fn run_window(
    session: &mut Session,
    samples: &[f32],
    language: &str,
    gigaam: bool,
) -> Result<transcribe_cpp::Transcript> {
    let run = RunOptions {
        language: (!gigaam && !language.is_empty()).then(|| language.to_owned()),
        timestamps: if gigaam {
            TimestampKind::Token
        } else {
            TimestampKind::Auto
        },
        ..Default::default()
    };
    session
        .run(samples, &run)
        .map_err(|error| CoreError::Recognition(error.to_string()))
}

#[cfg(feature = "asr")]
fn convert_output(
    output: transcribe_cpp::Transcript,
    window: Range<usize>,
    gigaam: bool,
    people: &mut Vec<String>,
) -> Vec<Phrase> {
    if gigaam {
        let tokens = output
            .tokens
            .iter()
            .map(|token| {
                Some(crate::timing::Token {
                    text: token.text.clone(),
                    start_ms: usize::try_from(token.t0_ms).ok()?,
                    end_ms: usize::try_from(token.t1_ms).ok()?,
                })
            })
            .collect::<Option<Vec<_>>>();
        if let Some(tokens) = tokens {
            let words = crate::timing::words(&tokens, &output.text, &window);
            let phrases = crate::timing::phrases(&words, &window, &[], false, people);
            if !phrases.is_empty() {
                return phrases;
            }
        }
    }
    let start_window = window.start as f64 / 16_000.0;
    let end_window = window.end as f64 / 16_000.0;
    let mut previous_end = start_window;
    let mut phrases = Vec::new();
    for segment in output.segments {
        let text = segment.text.trim().to_owned();
        let start = previous_end
            .max(start_window + segment.t0_ms as f64 / 1000.0)
            .min(end_window);
        let end = (start_window + segment.t1_ms as f64 / 1000.0).min(end_window);
        if end > start && !text.is_empty() {
            phrases.push(Phrase::new(start, end, 0, text));
            previous_end = end;
        }
    }
    if phrases.is_empty() {
        let text = output.text.trim();
        if !text.is_empty() && end_window > start_window {
            phrases.push(Phrase::new(start_window, end_window, 0, text));
        }
    }
    phrases
}

#[cfg(feature = "asr")]
fn detect(samples: &[f32], path: &Path, aligned: bool) -> Result<Vec<Range<usize>>> {
    let options = ModelOptions {
        backend: Backend::Cpu,
        ..Default::default()
    };
    let model = Model::load_with(path, &options)
        .map_err(|error| CoreError::Recognition(error.to_string()))?;
    let mut session = model
        .vad_session()
        .map_err(|error| CoreError::Recognition(error.to_string()))?;
    let mut run = VadOptions::default();
    if aligned {
        run.min_speech_ms = 100;
        run.min_silence_ms = 100;
        run.speech_pad_ms = 0;
        run.max_speech_ms = 0;
    } else {
        run.max_speech_ms = 21_000;
        run.speech_pad_ms = 90;
        run.min_silence_ms = 350;
    }
    let result = session
        .run(samples, &run)
        .map_err(|error| CoreError::Recognition(error.to_string()))?;
    let mut ranges: Vec<Range<usize>> = Vec::new();
    for part in result.segments {
        let Ok(start) = usize::try_from(part.start_sample) else {
            continue;
        };
        let Ok(end) = usize::try_from(part.end_sample) else {
            continue;
        };
        let start = start.max(ranges.last().map_or(0, |range| range.end));
        let end = end.min(samples.len());
        if end > start {
            ranges.push(start..end);
        }
    }
    Ok(ranges)
}

/// One square-root-scaled peak per 20 ms, also used by the native timeline.
#[cfg(feature = "asr")]
pub(crate) fn peaks(samples: &[f32]) -> Vec<u8> {
    samples
        .chunks(320)
        .map(|chunk| {
            let peak = chunk
                .iter()
                .fold(0.0_f32, |peak, sample| peak.max(sample.abs()));
            (peak.min(1.0).sqrt() * 255.0).round() as u8
        })
        .collect()
}

#[cfg(feature = "asr")]
fn energy_windows(wave: &[u8], count: usize, aligned: bool) -> Vec<Range<usize>> {
    let threshold = (wave.iter().copied().max().unwrap_or(0) as usize / 8).clamp(3, 28);
    let mut start = None;
    let mut last = 0;
    let mut result = Vec::new();
    for (index, peak) in wave.iter().copied().enumerate() {
        if usize::from(peak) > threshold {
            if start.is_none() {
                start = Some(index.saturating_sub(if aligned { 0 } else { 6 }));
            }
            last = index;
        }
        if let Some(first) = start
            && (index.saturating_sub(last) >= (if aligned { 6 } else { 17 })
                || index + 1 == wave.len())
        {
            let end = ((last + if aligned { 1 } else { 8 }) * 320).min(count);
            if end.saturating_sub(first * 320) >= (if aligned { 1600 } else { 3200 }) {
                result.push(first * 320..end);
            }
            start = None;
        }
    }
    result
}

#[cfg(feature = "asr")]
pub fn recognize_file(
    source: &Path,
    model_path: &Path,
    language: &str,
    model: SpeechModel,
) -> Result<Transcript> {
    recognize_file_with_peaks(source, model_path, language, model).map(|(transcript, _)| transcript)
}

#[cfg(feature = "asr")]
pub fn recognize_file_with_peaks(
    source: &Path,
    model_path: &Path,
    language: &str,
    model: SpeechModel,
) -> Result<(Transcript, Vec<u8>)> {
    recognize_progress(source, model_path, language, model, |_| {})
}

fn recognize_progress(
    source: &Path,
    model_path: &Path,
    language: &str,
    model: SpeechModel,
    mut progress: impl FnMut(f64),
) -> Result<(Transcript, Vec<u8>)> {
    if !model.is_speech() {
        return Err(CoreError::InvalidArgument("not a speech model"));
    }
    model.verify(model_path)?;
    let mut vad = None;
    if let Some(parent) = model_path.parent() {
        for detector in [SpeechModel::Silero63, SpeechModel::Silero62] {
            let Some(name) = detector.filename() else {
                continue;
            };
            let path = parent.join(name);
            if path.try_exists()? {
                detector.verify(&path)?;
                vad = Some(path);
                break;
            }
        }
    }
    with_pcm(source, |samples| {
        progress(0.10);
        run_verified(
            samples,
            model_path,
            language,
            model.is_gigaam(),
            vad.as_deref(),
            progress,
        )
    })
}

#[cfg(feature = "asr")]
pub(crate) fn with_pcm<T>(source: &Path, run: impl FnOnce(&[f32]) -> Result<T>) -> Result<T> {
    let temporary = tempfile::tempdir()?;
    let pcm = temporary.path().join("samples.f32le");
    crate::media::MediaTools::default().extract_pcm(source, &pcm)?;
    let file = std::fs::File::open(pcm)?;
    // SAFETY: FFmpeg has exited and this private temporary file is mapped
    // read-only. It remains alive and unmodified for the entire recognition
    // call. Every bit pattern is a valid f32; alignment is checked below.
    let bytes = unsafe { memmap2::Mmap::map(&file)? };
    if bytes.len() < 640 {
        return Err(CoreError::InvalidArgument(
            "recording has no speech samples",
        ));
    }
    let (prefix, samples, suffix) = unsafe { bytes.align_to::<f32>() };
    if !prefix.is_empty() || !suffix.is_empty() {
        return Err(CoreError::InvalidArgument("unaligned PCM data"));
    }
    #[cfg(target_endian = "little")]
    {
        run(samples)
    }
    #[cfg(not(target_endian = "little"))]
    {
        let native = samples
            .iter()
            .map(|sample| f32::from_bits(sample.to_bits().swap_bytes()))
            .collect::<Vec<_>>();
        run(&native)
    }
}

#[cfg(feature = "asr")]
#[derive(Debug, serde::Serialize, serde::Deserialize)]
pub struct ProcessedFile {
    pub media: MediaInfo,
    pub transcript: Transcript,
    #[serde(default, rename = "fileCreated", with = "crate::apple_date::optional")]
    pub file_created: Option<f64>,
    pub peaks: Vec<u8>,
}

/// Complete local import pipeline. Media becomes visible in managed storage
/// only after recognition succeeds and the source digest is verified again.
#[cfg(feature = "asr")]
pub fn process_file(
    source: &Path,
    model_path: &Path,
    language: &str,
    model: SpeechModel,
    storage: &Storage,
    id: uuid::Uuid,
) -> Result<ProcessedFile> {
    if source
        .to_str()
        .and_then(crate::source::local_path)
        .as_deref()
        != Some(source)
        || !source.is_file()
    {
        return Err(CoreError::InvalidArgument("source is not a local file"));
    }
    let probe = crate::media::MediaTools::default().probe(source)?;
    let original = identity(source)?;
    let file_created = std::fs::metadata(source)?.created().ok().map(unix_seconds);
    let original_digest = Storage::checksum(source)?;
    let path = storage
        .root()
        .join("Progress")
        .join(format!("{}.json", id.to_string().to_uppercase()));
    let mut last = -1.0;
    let mut report = |fraction: f64| {
        if fraction - last >= 0.005 {
            last = fraction;
            let _ = crate::storage::private_json(&path, &serde_json::json!({"fraction":fraction}));
        }
    };
    report(0.04);
    let (transcript, peaks) = recognize_progress(source, model_path, language, model, &mut report)?;
    if identity(source)? != original || Storage::checksum(source)? != original_digest {
        return Err(CoreError::InvalidArgument(
            "source changed during recognition",
        ));
    }

    report(0.92);
    let folder = storage.folder(id);
    crate::storage::private_dir(&folder)?;
    let _lock = crate::storage::exclusive_lock(&folder.join(".import.lock"))?;
    let extension = source
        .extension()
        .and_then(|value| value.to_str())
        .filter(|value| {
            !value.is_empty()
                && value.len() <= 8
                && value.chars().all(|ch| ch.is_ascii_alphanumeric())
        })
        .map(|value| value.to_ascii_lowercase())
        .unwrap_or_else(|| {
            if probe.video().is_some() {
                "mp4".into()
            } else {
                "m4a".into()
            }
        });
    // An interrupted import may already have published its file before the
    // shell committed the index. A retry with a different input must keep it.
    let mut filename = format!("media.{extension}");
    let initial = folder.join(&filename);
    if initial.try_exists()?
        && initial.symlink_metadata()?.is_file()
        && Storage::checksum(&initial)? != original_digest
    {
        filename = format!("media.{original_digest}.{extension}");
    }
    let destination = folder.join(filename.clone());
    let copy_digest = commit_copy(source, &destination, &original_digest)?;
    let copy = identity(&destination)?;
    storage.save_wave(id, &peaks)?;
    report(0.98);
    Ok(ProcessedFile {
        media: MediaInfo {
            filename,
            video: probe.video().is_some(),
            duration: probe.seconds(),
            compressed: false,
            extra_tracks: probe.extra_tracks(),
            original,
            copy,
            original_digest,
            copy_digest,
            standard_mp4: Some(probe.is_standard_mp4()),
            extra: Default::default(),
        },
        transcript,
        file_created,
        peaks,
    })
}

// The library commit follows this step on the shell's writer. A restarted job
// can reuse a previously published copy, but must never replace unrelated media.
fn commit_copy(source: &Path, destination: &Path, expected: &str) -> Result<String> {
    if destination.try_exists()? {
        if !destination.symlink_metadata()?.is_file() || Storage::checksum(destination)? != expected
        {
            return Err(CoreError::InvalidArgument("managed copy digest mismatch"));
        }
    } else {
        let parent = destination
            .parent()
            .ok_or(CoreError::InvalidArgument("media parent"))?;
        let mut temp = tempfile::NamedTempFile::new_in(parent)?;
        std::io::copy(&mut std::fs::File::open(source)?, temp.as_file_mut())?;
        temp.as_file().sync_all()?;
        if Storage::checksum(temp.path())? != expected {
            return Err(CoreError::InvalidArgument("managed copy digest mismatch"));
        }
        temp.persist_noclobber(destination).map_err(|e| e.error)?;
    }
    Ok(expected.to_owned())
}

fn unix_seconds(time: std::time::SystemTime) -> f64 {
    time.duration_since(std::time::UNIX_EPOCH)
        .map_or_else(|err| -err.duration().as_secs_f64(), |d| d.as_secs_f64())
}

#[cfg(windows)]
fn windows_identity(file: &std::fs::File) -> Result<(u64, u64)> {
    use std::os::windows::io::AsRawHandle;
    use windows_sys::Win32::Storage::FileSystem::{
        BY_HANDLE_FILE_INFORMATION, GetFileInformationByHandle,
    };
    let mut info = BY_HANDLE_FILE_INFORMATION::default();
    // SAFETY: the File owns a live handle and the output struct is writable.
    if unsafe { GetFileInformationByHandle(file.as_raw_handle(), &mut info) } == 0 {
        return Err(std::io::Error::last_os_error().into());
    }
    Ok((
        u64::from(info.dwVolumeSerialNumber),
        (u64::from(info.nFileIndexHigh) << 32) | u64::from(info.nFileIndexLow),
    ))
}

#[cfg(feature = "asr")]
pub(crate) fn identity(path: &Path) -> Result<FileIdentity> {
    let file = std::fs::File::open(path)?;
    let metadata = file.metadata()?;
    #[cfg(unix)]
    use std::os::unix::fs::MetadataExt;
    #[cfg(unix)]
    let (volume, inode) = (metadata.dev(), metadata.ino());
    #[cfg(windows)]
    let (volume, inode) = windows_identity(&file)?;
    let modified = unix_seconds(metadata.modified()?);
    Ok(FileIdentity {
        volume,
        inode,
        size: metadata.len() as i64,
        modified,
        extra: Default::default(),
    })
}

#[cfg(all(test, feature = "asr"))]
mod tests {
    use super::*;
    #[test]
    fn full_text_is_a_fallback_when_segments_are_missing() {
        let output = transcribe_cpp::Transcript {
            text: " Контрольная фраза. ".into(),
            ..Default::default()
        };
        let mut people = Vec::new();
        let phrases = convert_output(output, 0..16_000, false, &mut people);
        assert_eq!(phrases.len(), 1);
        assert_eq!(phrases[0].text, "Контрольная фраза.");
        assert_eq!((phrases[0].start, phrases[0].end), (0.0, 1.0));
    }
    #[test]
    fn energy_fallback_keeps_short_speech_and_long_silence_out() {
        let mut samples = vec![0.0_f32; 16_000 * 3];
        samples[16_000..17_600].fill(0.5);
        let wave = peaks(&samples);
        let windows = energy_windows(&wave, samples.len(), true);
        assert_eq!(windows.len(), 1);
        assert_eq!(windows[0], 16_000..17_600);
    }
    #[test]
    fn processed_file_json_matches_the_library_date_contract() {
        let identity = crate::FileIdentity {
            volume: 1,
            inode: 2,
            size: 3,
            modified: 978_307_300.0,
            extra: Default::default(),
        };
        let processed = ProcessedFile {
            media: MediaInfo {
                filename: "media.mp3".into(),
                video: false,
                duration: 1.0,
                compressed: false,
                extra_tracks: false,
                original: identity.clone(),
                copy: identity,
                original_digest: "a".into(),
                copy_digest: "a".into(),
                standard_mp4: Some(false),
                extra: Default::default(),
            },
            transcript: Transcript::default(),
            file_created: Some(978_307_300.0),
            peaks: vec![],
        };
        let json = serde_json::to_value(processed).unwrap();
        assert_eq!(json["fileCreated"], 100.0);
        assert_eq!(json["media"]["original"]["modified"], 100.0);
        assert!(json.get("file_created").is_none());
    }

    #[test]
    fn retry_reuses_verified_media_and_never_clobbers_conflicts() {
        let tmp = tempfile::tempdir().unwrap();
        let src = tmp.path().join("voice.mp3");
        let dest = tmp.path().join("media.mp3");
        std::fs::write(&src, b"synthetic").unwrap();
        let hash = Storage::checksum(&src).unwrap();
        commit_copy(&src, &dest, &hash).unwrap();
        let first = identity(&dest).unwrap();
        assert_ne!(first.inode, 0);
        assert_ne!(first.inode, identity(&src).unwrap().inode);
        commit_copy(&src, &dest, &hash).unwrap();
        assert_eq!(identity(&dest).unwrap(), first);
        std::fs::write(&src, b"new input").unwrap();
        assert!(commit_copy(&src, &dest, &Storage::checksum(&src).unwrap()).is_err());
        assert_eq!(std::fs::read(&dest).unwrap(), b"synthetic");
        assert!(matches!(
            SpeechModel::GigaAm4.verify(&src),
            Err(CoreError::InvalidModel)
        ));
        std::fs::File::create(&src)
            .unwrap()
            .set_len(1_241_056)
            .unwrap();
        assert!(matches!(
            SpeechModel::Silero62.verify(&src),
            Err(CoreError::InvalidModel)
        ));
    }

    #[test]
    fn process_requires_a_local_source_file() {
        let dir = tempfile::tempdir().unwrap();
        let error = process_file(
            Path::new("missing.mp3"),
            Path::new("missing.gguf"),
            "ru",
            SpeechModel::GigaAm4,
            &Storage::new(dir.path()),
            uuid::Uuid::new_v4(),
        )
        .unwrap_err();
        assert!(error.to_string().contains("local file"));
    }
}
