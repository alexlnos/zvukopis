//! Durable import boundary for native recorders. Only files below the
//! session UUID are read; nothing in a marker selects a file path.
use crate::{CoreError, MeetingSource, Recording, Result, Stage, Storage, asr, media::MediaTools};
use serde::{Deserialize, Serialize};
use std::path::{Path, PathBuf};
use unicode_segmentation::UnicodeSegmentation;
use uuid::Uuid;
mod fragmented;

#[derive(Serialize, Deserialize, Debug, Clone)]
pub struct Session {
    pub id: Uuid,
    pub project: Option<Uuid>,
    pub source: MeetingSource,
    pub title: String,
    pub transcribe: bool,
    pub diarize: bool,
    pub model: crate::SpeechModel,
    pub language: String,
    pub created: f64,
}

pub fn directory(store: &Storage, id: Uuid) -> PathBuf {
    store.root().join("Captures").join(id.to_string())
}
fn marker(store: &Storage, id: Uuid) -> PathBuf {
    directory(store, id).join("pending.json")
}

pub fn begin(store: &Storage, session: &Session) -> Result<PathBuf> {
    if !session.model.is_speech() || session.title.trim().is_empty() {
        return Err(CoreError::InvalidArgument("capture"));
    }
    let mut session = session.clone();
    session.title = session.title.trim().graphemes(true).take(200).collect();
    let base = store.root().join("Captures");
    crate::storage::private_dir(&base)?;
    let dir = directory(store, session.id);
    std::fs::create_dir(&dir)?;
    crate::storage::private_json(&marker(store, session.id), &session)?;
    #[cfg(unix)]
    {
        // Persist the two newly created directory entries as well as the marker.
        std::fs::File::open(&base)?.sync_all()?;
        std::fs::File::open(store.root())?.sync_all()?;
    }
    Ok(dir)
}

pub fn pending(store: &Storage) -> Result<Vec<Uuid>> {
    let base = store.root().join("Captures");
    if !base.exists() {
        return Ok(Vec::new());
    }
    let mut ids = Vec::new();
    for entry in std::fs::read_dir(base)? {
        let entry = entry?;
        if entry.file_type()?.is_dir()
            && let Ok(id) = Uuid::parse_str(&entry.file_name().to_string_lossy())
            && marker(store, id).is_file()
        {
            ids.push(id);
        }
    }
    Ok(ids)
}

fn trusted_file(path: &Path) -> bool {
    path.symlink_metadata()
        .is_ok_and(|m| m.is_file() && m.len() > 0)
}

// Disk-full errors and interrupted conversions may leave a previous scratch
// output. Never follow it or overwrite the raw capture. The writer lock is
// held by the caller until the managed file and waveform are durable.
fn convert(dir: &Path, output: &Path, ff: &mut std::process::Command) -> Result<()> {
    let temp = dir.join("recovered.mp4");
    if temp.symlink_metadata().is_ok() {
        std::fs::remove_file(&temp)?;
    }
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        ff.creation_flags(0x08000000);
    }
    if !ff.arg("-n").arg(&temp).status()?.success() || !trusted_file(&temp) {
        let _ = std::fs::remove_file(&temp);
        return Err(CoreError::InvalidArgument(
            "Встречу пока не удалось восстановить.",
        ));
    }
    std::fs::OpenOptions::new()
        .write(true)
        .open(&temp)?
        .sync_all()?;
    crate::storage::atomic_replace(&temp, output)
}

// Video recorded on Windows can begin without either audio device.
// Only open the late microphone after consent. Its clock excludes pauses.
// Keep all original fragments and PCM until the library commit is durable.
fn mix_video(dir: &Path, source: &Path, output: &Path) -> Result<()> {
    let probe = MediaTools::default().probe_capture(source)?;
    let mut ff = std::process::Command::new("ffmpeg");
    ff.args([
        "-nostdin",
        "-loglevel",
        "error",
        "-protocol_whitelist",
        "file,pipe",
        "-format_whitelist",
        "mov,mp4,m4a,3gp,3g2,mj2",
        "-i",
    ])
    .arg(source);
    // Even if a driver unexpectedly supplies an audio track, the explicit
    // no-audio choice wins. A later approved microphone has its own PCM.
    let original_audio = !dir.join("silent.video").try_exists()? && probe.audio().is_some();
    let pcm = dir.join("capture.pcm");
    if trusted_file(&pcm) {
        let delay = dir.join("microphone.ms");
        let invalid = || CoreError::InvalidArgument("microphone position");
        if !trusted_file(&delay) || delay.metadata()?.len() > 16 {
            return Err(invalid());
        }
        let offset = std::fs::read_to_string(delay)?
            .trim()
            .parse::<u64>()
            .map_err(|_| invalid())?;
        if offset as f64 > probe.seconds() * 1000. + 2500. {
            return Err(invalid());
        }
        ff.args(["-f", "s16le", "-ar", "48000", "-ac", "2", "-i"])
            .arg(pcm);
        let filter = if original_audio {
            format!(
                "[1:a]adelay={offset}:all=1,apad[m];[0:a][m]amix=inputs=2:duration=longest:normalize=0[a]"
            )
        } else {
            format!("[1:a]adelay={offset}:all=1,apad[a]")
        };
        ff.args(["-filter_complex", &filter, "-map", "[a]"]);
    } else if original_audio {
        ff.args(["-map", "0:a:0"]);
    } else {
        ff.args([
            "-f",
            "lavfi",
            "-i",
            "anullsrc=r=48000:cl=stereo",
            "-map",
            "1:a:0",
        ]);
    }
    ff.args([
        "-t",
        &probe.seconds().to_string(),
        "-map",
        "0:v:0",
        "-c:v",
        "copy",
        "-c:a",
        "aac",
        "-movflags",
        "+faststart",
    ]);
    convert(dir, output, &mut ff)
}

pub fn finish(store: &Storage, id: Uuid) -> Result<Recording> {
    let session: Session = serde_json::from_slice(&std::fs::read(marker(store, id))?)?;
    if session.id != id || !directory(store, id).symlink_metadata()?.is_dir() {
        return Err(CoreError::InvalidArgument("capture identity"));
    }
    let path = store.folder(id).join("media.mp4");
    let input = directory(store, id).join("meeting.mp4");
    let dir = directory(store, id);
    let _session = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .open(dir.join("writer.lock"))?;
    _session
        .try_lock()
        .map_err(|_| CoreError::InvalidArgument("Идёт запись."))?;
    if !path.try_exists()?
        && !trusted_file(&input)
        && session.source == MeetingSource::Audio
        && trusted_file(&dir.join("capture.pcm"))
    {
        let mut ff = std::process::Command::new("ffmpeg");
        ff.args([
            "-nostdin",
            "-loglevel",
            "quiet",
            "-f",
            "s16le",
            "-ar",
            "48000",
            "-ac",
            "2",
            "-i",
        ])
        .arg(dir.join("capture.pcm"))
        .args(["-c:a", "aac", "-movflags", "+faststart"]);
        convert(&dir, &input, &mut ff)?;
    }
    if !path.try_exists()? && !trusted_file(&input) && trusted_file(&dir.join("capture.mkv")) {
        let mut ff = std::process::Command::new("ffmpeg");
        ff.args([
            "-nostdin",
            "-loglevel",
            "quiet",
            "-protocol_whitelist",
            "file,pipe",
            "-format_whitelist",
            "matroska,webm",
            "-i",
        ])
        .arg(dir.join("capture.mkv"))
        .args([
            "-map",
            "0:a:0",
            "-map",
            "0:v:0?",
            "-c:v",
            "libx264",
            "-preset",
            "veryfast",
            "-pix_fmt",
            "yuv420p",
            "-c:a",
            "aac",
            "-movflags",
            "+faststart",
        ]);
        convert(&dir, &input, &mut ff)?;
    }
    // ScreenRecorderLib writes fragmented MP4 directly. A power cut can
    // leave a readable header advertising samples that never reached disk.
    let repaired;
    let source = if trusted_file(&path) {
        &path
    } else if session.source != MeetingSource::Audio
        && trusted_file(&input)
        && let Some(prefix) = fragmented::recover(&input)?
    {
        repaired = prefix;
        &repaired
    } else {
        &input
    };
    if !trusted_file(source) {
        return Err(CoreError::InvalidArgument("Нет готового файла встречи."));
    }
    let mixed = dir.join("mixed.mp4");
    let source = if source != &path
        && session.source != MeetingSource::Audio
        && (dir.join("silent.video").try_exists()? || trusted_file(&dir.join("capture.pcm")))
    {
        mix_video(&dir, source, &mixed)?;
        &mixed
    } else {
        source
    };
    let tools = MediaTools::default();
    let probe = tools.probe(source)?;
    if !probe.seconds().is_finite()
        || probe.seconds() <= 0.
        || (session.source != MeetingSource::Audio && probe.video().is_none())
    {
        return Err(CoreError::InvalidArgument(
            "Не удалось проверить дорожки встречи.",
        ));
    }
    let before = asr::identity(source)?;
    let hash = Storage::checksum(source)?;
    let (samples, peaks) = tools.capture_wave(source)?;
    let actual = samples as f64 / 16_000.;
    if (actual - probe.seconds()).abs() > 2.0 + (actual * 0.005) {
        return Err(CoreError::InvalidArgument(
            "Расходится длительность дорожек.",
        ));
    }
    if asr::identity(source)? != before || Storage::checksum(source)? != hash {
        return Err(CoreError::InvalidArgument("Файл встречи изменился."));
    }
    crate::storage::private_dir(&store.folder(id))?;
    if source != &path {
        if path.try_exists()? {
            return Err(CoreError::InvalidArgument("capture already exists"));
        }
        std::fs::OpenOptions::new()
            .write(true)
            .open(source)?
            .sync_all()?;
        crate::storage::atomic_replace(source, &path)?;
        #[cfg(unix)]
        if let Some(parent) = path.parent().and_then(Path::parent) {
            std::fs::File::open(parent)?.sync_all()?;
        }
    }
    let identity = asr::identity(&path)?;
    store.save_wave(id, &peaks)?;
    let mut record = Recording::new(path);
    record.id = id;
    record.created = session.created;
    record.project_id = session.project;
    record.capture = Some(session.source);
    record.title = session.title;
    record.diarize = session.diarize;
    record.model = session.model;
    record.language = session.language;
    // A selected input can remain completely quiet, including a microphone
    // enabled near the end. Keep the media but do not enqueue empty audio.
    let silent = peaks.iter().all(|&peak| peak == 0)
        || trusted_file(&dir.join("silent.mkv"))
        || (trusted_file(&dir.join("silent.video")) && !trusted_file(&dir.join("capture.pcm")));
    record.status = if session.transcribe && !silent {
        Stage::Queued
    } else {
        Stage::Ready
    };
    record.media = Some(crate::MediaInfo {
        filename: "media.mp4".into(),
        video: probe.video().is_some(),
        duration: probe.seconds(),
        compressed: false,
        extra_tracks: probe.extra_tracks(),
        original: identity.clone(),
        copy: identity,
        original_digest: hash.clone(),
        copy_digest: hash,
        standard_mp4: Some(probe.is_standard_mp4()),
        extra: Default::default(),
    });
    Ok(record)
}

pub fn acknowledge(store: &Storage, id: Uuid) -> Result<()> {
    let dir = directory(store, id);
    if !dir.symlink_metadata()?.is_dir() || !trusted_file(&marker(store, id)) {
        return Err(CoreError::StaleLibrary);
    }
    let lock = std::fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join("writer.lock"))?;
    lock.try_lock()
        .map_err(|_| CoreError::InvalidArgument("Идёт запись."))?;
    let record = store
        .load()?
        .recordings
        .into_iter()
        .find(|r| r.id == id && r.capture.is_some())
        .ok_or(CoreError::StaleLibrary)?;
    let file = store.copy(&record).ok_or(CoreError::StaleLibrary)?;
    if file != store.folder(id).join("media.mp4")
        || !trusted_file(&file)
        || Storage::checksum(&file)? != record.media.unwrap().copy_digest
    {
        return Err(CoreError::StaleLibrary);
    }
    std::fs::remove_file(marker(store, id))?;
    drop(lock);
    for name in [
        "capture.mkv",
        "silent.video",
        "silent.mkv",
        "microphone.ms",
        "mixed.mp4",
        "writer.lock",
        "capture.pcm",
        "recovered.mp4",
        "meeting.mp4",
        "prefix.mp4",
    ] {
        let _ = std::fs::remove_file(directory(store, id).join(name));
    }
    let _ = std::fs::remove_dir(directory(store, id));
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn marker_survives_empty_output_and_uncommitted_index() {
        let d = tempfile::tempdir().unwrap();
        let storage = Storage::new(d.path());
        let session = Session {
            id: Uuid::new_v4(),
            project: None,
            source: MeetingSource::Audio,
            title: format!("  {}x ", "е\u{301}".repeat(200)),
            transcribe: false,
            diarize: false,
            model: crate::SpeechModel::GigaAm4,
            language: "ru".into(),
            created: 1.,
        };
        begin(&storage, &session).unwrap();
        let saved: Session =
            serde_json::from_slice(&std::fs::read(marker(&storage, session.id)).unwrap()).unwrap();
        assert_eq!(saved.title, "е\u{301}".repeat(200));
        assert!(begin(&storage, &session).is_err());
        assert!(finish(&storage, session.id).is_err());
        assert!(acknowledge(&storage, session.id).is_err());
        assert_eq!(pending(&storage).unwrap(), [session.id]);
    }
}
