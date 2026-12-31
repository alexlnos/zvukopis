//! The shell owns the library transaction and the system Trash. The worker
//! stages a new name and only reclaims the old copy after a durable commit.
use crate::{
    CoreError, FileIdentity, Library, MediaInfo, Recording, Result, Stage, Storage,
    asr::identity,
    media::{FORMATS, MediaTools, Rates, media_command},
    storage,
};
use serde_json::{Value, json};
use std::{
    fs,
    path::{Path, PathBuf},
};
use uuid::Uuid;

fn regular(path: &Path) -> bool {
    path.is_absolute()
        && path.to_str().and_then(crate::source::local_path).as_deref() == Some(path)
        && path.symlink_metadata().is_ok_and(|m| m.is_file())
}

fn same_file(a: &FileIdentity, b: &FileIdentity) -> bool {
    a.inode == b.inode && a.volume == b.volume
}

fn matches(path: &Path, expected: &FileIdentity) -> bool {
    regular(path)
        && identity(path).is_ok_and(|a| {
            // The Foundation epoch conversion and JSON may round the last digit.
            same_file(&a, expected)
                && a.size == expected.size
                && (a.modified - expected.modified).abs() < 0.000001
        })
}

fn verified(path: &Path, expected: &FileIdentity, digest: &str) -> bool {
    matches(path, expected)
        && Storage::checksum(path).is_ok_and(|s| s == digest)
        && matches(path, expected)
}

fn managed(store: &Storage, r: &Recording) -> Result<PathBuf> {
    let path = store.copy(r).ok_or(CoreError::MediaChanged)?;
    let folder = store.folder(r.id);
    let media = store.root().join("Media");
    if ![media, folder]
        .iter()
        .all(|p| p.symlink_metadata().is_ok_and(|m| m.is_dir()))
        || !path
            .file_name()
            .unwrap()
            .as_encoded_bytes()
            .iter()
            .all(|c| c.is_ascii_alphanumeric() || b".-_".contains(c))
    {
        return Err(CoreError::MediaChanged);
    }
    Ok(path)
}

fn referenced(lib: &Library, r: &Recording, file: &FileIdentity) -> bool {
    lib.recordings.iter().any(|other| {
        other.id != r.id
            && (other.media.as_ref().is_some_and(|m| {
                same_file(file, &m.copy) || (!other.original_moved && same_file(file, &m.original))
            }) || (!other.original_moved
                && regular(&other.source)
                && identity(&other.source).is_ok_and(|s| same_file(&s, file))))
    })
}

fn encode(tools: &MediaTools, r: &Recording, old: &MediaInfo, target: &Path) -> Result<()> {
    let probe = tools.probe(&r.source)?;
    let video = probe.video();
    if video.is_some() != old.video
        || (probe.seconds() - old.duration).abs() > 0.35
        || probe.extra_tracks() != old.extra_tracks
    {
        return Err(CoreError::MediaChanged);
    }
    let channels = probe
        .audio()
        .and_then(|a| a.channels)
        .unwrap_or(2)
        .clamp(1, 2);
    let rates = Rates::new(
        old.original.size as u64,
        probe.seconds(),
        channels,
        video.and_then(|v| v.width),
        video.and_then(|v| v.height),
    );
    let input = |source: &Path| {
        let mut command = media_command(&tools.ffmpeg);
        command
            .args([
                "-nostdin",
                "-v",
                "error",
                "-xerror",
                "-protocol_whitelist",
                "file,pipe",
                "-format_whitelist",
                FORMATS,
                "-i",
            ])
            .arg(source)
            .args(["-map", "0:a:0"]);
        command
    };
    let mut command = input(&r.source);
    if let Some(v) = video {
        command.args(["-map", &format!("0:{}", v.index), "-vf",
            "scale=w='min(1920,iw)':h='min(1080,ih)':force_original_aspect_ratio=decrease:force_divisible_by=2,format=yuv420p", "-c:v"]);
        #[cfg(windows)]
        command.arg("libopenh264");
        #[cfg(target_os = "macos")]
        command.args(["h264_videotoolbox", "-allow_sw", "1"]);
        #[cfg(target_os = "linux")]
        command.args(["libx264", "-preset", "veryfast"]);
        command.args(["-b:v", &format!("{}k", rates.video)]);
    }
    let result = command
        .args([
            "-map_metadata",
            "-1",
            "-map_chapters",
            "-1",
            "-ac",
            &channels.to_string(),
            "-c:a",
            "aac",
            "-b:a",
            &format!("{}k", rates.audio),
            "-movflags",
            "+faststart",
            "-f",
            "mp4",
            "-y",
        ])
        .arg(target)
        .output()?;
    if !result.status.success() {
        return Err(CoreError::MediaTool(result.status.code().unwrap_or(-1)));
    }
    let copy = tools.probe(target)?;
    if !copy.is_standard_mp4()
        || copy.video().is_some() != old.video
        || (copy.seconds() - old.duration).abs() > 0.35
    {
        return Err(CoreError::MediaChanged);
    }
    let check = input(target)
        .args(["-map", "0:v:0?", "-f", "null", "-"])
        .output()?;
    if !check.status.success() {
        return Err(CoreError::MediaTool(check.status.code().unwrap_or(-1)));
    }
    Ok(())
}

fn reduce(store: &Storage, r: &Recording, old: &MediaInfo, path: &Path) -> Result<Value> {
    let dir = store.folder(r.id);
    let _lock = storage::exclusive_lock(&dir.join(".import.lock"))?;
    // The desktop owns this worker's private temp directory. If the user
    // stops FFmpeg, the shell reaps the partial encode along with the worker.
    let temp = tempfile::NamedTempFile::new()?;
    encode(&MediaTools::default(), r, old, temp.path())?;
    temp.as_file().sync_all()?;
    let copy = identity(temp.path())?;
    if copy.size >= old.copy.size {
        return Err(CoreError::CopyNotSmaller);
    }
    let mut new = MediaInfo {
        filename: format!("media.{}.mp4", Uuid::new_v4()),
        copy,
        copy_digest: Storage::checksum(temp.path())?,
        standard_mp4: Some(true),
        compressed: true,
        ..old.clone()
    };
    if !verified(&r.source, &old.original, &old.original_digest)
        || !verified(path, &old.copy, &old.copy_digest)
        || !store.load()?.recordings.iter().any(|live| {
            live.id == r.id
                && live.source == r.source
                && live.media == r.media
                && !live.original_moved
                && live.status == Stage::Ready
        })
    {
        return Err(CoreError::MediaChanged);
    }
    let destination = dir.join(&new.filename);
    if let Err(e) = temp.persist_noclobber(&destination) {
        if e.error.kind() != std::io::ErrorKind::CrossesDevices {
            return Err(e.error.into());
        }
        // A tmpfs or a library on another disk needs a final local staging
        // file. Publish only after rechecking it and use its own file ID.
        let copy_size = new.copy.size;
        let mut local = tempfile::NamedTempFile::new_in(&dir)?;
        std::io::copy(&mut e.file.reopen()?, local.as_file_mut())?;
        local.as_file().sync_all()?;
        new.copy = identity(local.path())?;
        if new.copy.size != copy_size || Storage::checksum(local.path())? != new.copy_digest {
            return Err(CoreError::MediaChanged);
        }
        local.persist_noclobber(&destination).map_err(|e| e.error)?;
    }
    Ok(serde_json::to_value(new)?)
}

fn finish(
    store: &Storage,
    lib: &Library,
    r: &Recording,
    live: &MediaInfo,
    old: MediaInfo,
) -> Result<Value> {
    let path = managed(store, r)?;
    let previous = managed(
        store,
        &Recording {
            media: Some(old.clone()),
            ..r.clone()
        },
    )?;
    if r.status != Stage::Ready
        || r.capture.is_some()
        || live.standard_mp4 != Some(true)
        || !live.compressed
        || old.standard_mp4 == Some(true)
        || old.original_digest != live.original_digest
        || old.original != live.original
        || old.copy.size <= live.copy.size
        || same_file(&old.copy, &live.original)
        || same_file(&old.copy, &live.copy)
        || referenced(lib, r, &old.copy)
        || !verified(&path, &live.copy, &live.copy_digest)
        || !verified(&previous, &old.copy, &old.copy_digest)
        || !matches(&path, &live.copy)
    {
        return Err(CoreError::MediaChanged);
    }
    fs::remove_file(previous)?;
    Ok(json!(true))
}

pub fn run(store: &Storage, id: Uuid, action: &str, mut input: Value) -> Result<Value> {
    let _lock = if action == "finish_copy" || action == "verify_trash" {
        Some(storage::exclusive_lock(
            &store.root().join(".library.lock"),
        )?)
    } else {
        None
    };
    let library = store.load()?;
    let r = library
        .recordings
        .iter()
        .find(|r| r.id == id)
        .ok_or(CoreError::StaleLibrary)?;
    let m = r.media.as_ref().ok_or(CoreError::MediaChanged)?;
    if action == "finish_copy" {
        return finish(
            store,
            &library,
            r,
            m,
            serde_json::from_value(input["previous"].take())?,
        );
    }
    let path = managed(store, r)?;
    let available = !r.original_moved && regular(&r.source);
    let original = available && verified(&r.source, &m.original, &m.original_digest);
    let copy = verified(&path, &m.copy, &m.copy_digest);
    let valid = original
        && copy
        && r.capture.is_none()
        && r.status == Stage::Ready
        && !same_file(&m.copy, &m.original)
        && matches(&r.source, &m.original)
        && !r
            .source
            .canonicalize()?
            .starts_with(store.root().canonicalize()?);
    let can_reduce = valid && m.standard_mp4 != Some(true);
    let can_trash = valid && !m.extra_tracks && !referenced(&library, r, &m.original);
    let confirmed = input["confirmed"] == true;
    match action {
        "media_info" => Ok(json!({
            "source":r.source, "copy":path, "originalAvailable":available,
            "originalMatches":original, "copyMatches":copy, "canReduce":can_reduce,
            "canTrash":can_trash, "originalBytes":m.original.size, "copyBytes":m.copy.size,
            "video":m.video, "extraTracks":m.extra_tracks, "duration":m.duration,
            "originalMoved":r.original_moved,"standardMP4":m.standard_mp4.unwrap_or(false),
            "compressed":m.compressed
        })),
        "verify_trash"
            if confirmed
                && can_trash
                && matches(&r.source, &m.original)
                && matches(&path, &m.copy) =>
        {
            Ok(json!(r.source))
        }
        "reduce_copy" if confirmed && can_reduce => reduce(store, r, m, &path),
        _ => Err(CoreError::MediaChanged),
    }
}
