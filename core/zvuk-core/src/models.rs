//! Shared, allow-listed model installer. Only public model IDs enter the
//! network boundary. The caller runs it on a worker and owns cancellation.
use crate::{CoreError, Result, SpeechModel, Storage};
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::Duration;

#[derive(serde::Serialize)]
pub struct ModelInfo {
    pub model: SpeechModel,
    pub title: &'static str,
    pub detail: &'static str,
    pub size: &'static str,
    pub bytes: u64,
    pub installed: bool,
    pub speech: bool,
    pub downloadable: bool,
}

pub fn catalog(storage: &Storage) -> Vec<ModelInfo> {
    use SpeechModel::*;
    [
        (GigaAm4, "Русский и английский · RNNT Q8", "255 МБ"),
        (GigaAm3, "Русский · RNNT Q8", "274 МБ"),
        (WhisperSmall, "Многоязычная · F16", "493 МБ"),
        (WhisperTurbo, "Многоязычная · F16", "1,63 ГБ"),
        (Silero63, "Поиск речи и коротких пауз", "1,24 МБ"),
        (Silero62, "Определяет участки речи и паузы", "1,24 МБ"),
    ]
    .into_iter()
    .map(|(model, detail, size)| {
        let path = model.filename().map(|name| storage.models().join(name));
        ModelInfo {
            model,
            title: model.title(),
            detail,
            size,
            bytes: model.spec().map_or(0, |s| s.0),
            installed: path.is_some_and(|p| model.verify(&p).is_ok()),
            speech: model.is_speech(),
            downloadable: revision(model).is_some(),
        }
    })
    .chain(speaker_model(storage))
    .collect()
}

#[cfg(feature = "diarization-cpu")]
fn speaker_model(storage: &Storage) -> Option<ModelInfo> {
    Some(ModelInfo {
        model: SpeechModel::Voices,
        title: SpeechModel::Voices.title(),
        detail: "Pyannote Community-1 · локально на процессоре",
        size: "32,7 МБ",
        bytes: crate::speakers::size(),
        installed: crate::speakers::verified(storage),
        speech: false,
        downloadable: true,
    })
}

#[cfg(not(feature = "diarization-cpu"))]
fn speaker_model(_: &Storage) -> Option<ModelInfo> {
    None
}

// Same immutable revisions as the Swift installer.
fn revision(model: SpeechModel) -> Option<&'static str> {
    use SpeechModel::*;
    match model {
        GigaAm4 => Some("442d9ac7b0e71f6db48ad8021600a51bf48509c8"),
        GigaAm3 => Some("3efd5b39882ceadca5570a8fb9fa1a2c801d6d6d"),
        WhisperSmall => Some("4afdc7942ecf1997f359deae48a63506b062eac4"),
        WhisperTurbo => Some("18ada752005f5fddef499256f9a458d0b37a203a"),
        Silero62 => Some("a9b2d61c20ae4ddf3644edb34969e8185a485448"),
        Silero63 => Some(crate::silero63::REV),
        _ => None,
    }
}

pub(crate) fn fetch(
    url: &str,
    path: &Path,
    total: u64,
    progress: &mut impl FnMut(u64, u64) -> bool,
) -> Result<()> {
    #[cfg(windows)]
    let mut command = {
        use std::os::windows::process::CommandExt;
        let mut cmd = Command::new(
            Path::new(&std::env::var_os("SystemRoot").ok_or(CoreError::DownloadFailed)?)
                .join("System32/curl.exe"),
        );
        cmd.creation_flags(0x08000000);
        cmd
    };
    #[cfg(not(windows))]
    let mut command = Command::new("curl");
    let mut child = command
        .args([
            "-q",
            "--silent",
            "--fail",
            "--location",
            "--proto",
            "=https",
            "--proto-redir",
            "=https",
            "--connect-timeout",
            "25",
            "--max-time",
            "1800",
            "--speed-time",
            "60",
            "--speed-limit",
            "256",
            "--max-filesize",
            // Older curl also applies this cap to HTTP redirect bodies,
            // which may exceed the size of our four-byte metadata file.
            // Verify the exact final file length and SHA-256 separately.
            &total.max(16 * 1024).to_string(),
            "--output",
        ])
        .arg(path)
        .arg(url)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(|_| CoreError::DownloadFailed)?;
    let result = (|| loop {
        if let Some(exit) = child.try_wait()? {
            return if exit.success() {
                Ok(())
            } else {
                Err(CoreError::DownloadFailed)
            };
        }
        let n = path.metadata()?.len();
        if n > total {
            return Err(CoreError::InvalidModel);
        }
        if !progress(n, total) {
            return Err(CoreError::DownloadCancelled);
        }
        std::thread::sleep(Duration::from_millis(120));
    })();
    if result.is_err() {
        let _ = child.kill();
        let _ = child.wait();
    }
    result
}

fn install_with<F: FnMut(u64, u64) -> bool>(
    storage: &Storage,
    model: SpeechModel,
    mut progress: F,
    transfer: impl FnOnce(&str, &Path, u64, &mut F) -> Result<()>,
) -> Result<()> {
    let rev = revision(model).ok_or(CoreError::Unsupported)?;
    let file = model.filename().ok_or(CoreError::Unsupported)?;
    let (total, _) = model.spec().ok_or(CoreError::Unsupported)?;
    let models = storage.models();
    crate::storage::private_dir(&models)?;
    let (url, total) = if model == SpeechModel::Silero63 {
        (
            format!(
                "https://raw.githubusercontent.com/snakers4/silero-vad/{rev}/src/silero_vad/data/silero_vad.jit"
            ),
            crate::silero63::BYTES,
        )
    } else {
        (
            format!(
                "https://huggingface.co/handy-computer/{}-gguf/resolve/{rev}/{file}",
                model.id()
            ),
            total,
        )
    };
    let temp = tempfile::Builder::new()
        .prefix(".download-")
        .suffix(".part")
        .tempfile_in(&models)?;
    transfer(&url, temp.path(), total, &mut progress)?;
    if !progress(total, total) {
        return Err(CoreError::DownloadCancelled);
    }
    if model == SpeechModel::Silero63 {
        crate::silero63::convert(temp.path())?;
    }
    model.verify(temp.path())?;
    temp.as_file().sync_all()?;
    if !progress(total, total) {
        return Err(CoreError::DownloadCancelled);
    }
    let _lock = crate::storage::exclusive_lock(&models.join(".models.lock"))?;
    temp.persist(models.join(file)).map_err(|e| e.error)?;
    Ok(())
}

pub fn install(
    storage: &Storage,
    model: SpeechModel,
    progress: impl FnMut(u64, u64) -> bool,
) -> Result<()> {
    #[cfg(feature = "diarization-cpu")]
    if model == SpeechModel::Voices {
        return crate::speakers::install(storage, progress);
    }
    install_with(storage, model, progress, fetch)
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn only_pinned_verified_models_are_downloadable() {
        let dir = tempfile::tempdir().unwrap();
        let storage = Storage::new(dir.path());
        let rows = catalog(&storage);
        assert_eq!(
            rows.iter().filter(|m| m.downloadable).count(),
            6 + usize::from(cfg!(feature = "diarization-cpu"))
        );
        for row in rows.iter().filter(|m| m.downloadable) {
            assert!(!row.installed && row.bytes > 0);
            if row.model == SpeechModel::Voices {
                continue;
            }
            let rev = revision(row.model).unwrap();
            assert_eq!(rev.len(), 40);
            assert!(rev.bytes().all(|b| b.is_ascii_hexdigit()));
        }
    }
    #[test]
    fn pinned_silero_conversion_rejects_corruption_and_checks_output() {
        let dir = tempfile::tempdir().unwrap();
        let store = Storage::new(dir.path());
        let model = SpeechModel::Silero63;
        let install_fixture = |source: Option<&Path>| {
            install_with(
                &store,
                model,
                |_, _| true,
                |url, file, total, _| {
                    assert!(url.ends_with("/src/silero_vad/data/silero_vad.jit"));
                    if let Some(source) = source {
                        std::fs::copy(source, file)?;
                    } else {
                        std::fs::File::create(file)?.set_len(total)?;
                    }
                    Ok(())
                },
            )
        };
        assert!(matches!(
            install_fixture(None),
            Err(CoreError::InvalidModel)
        ));
        if let Some(source) = std::env::var_os("ZV_TEST_SILERO63") {
            install_fixture(Some(Path::new(&source))).unwrap();
            model
                .verify(&store.models().join(model.filename().unwrap()))
                .unwrap();
        }
    }
    #[test]
    fn interrupted_corrupt_and_cancelled_downloads_keep_previous_weights() {
        let dir = tempfile::tempdir().unwrap();
        let storage = Storage::new(dir.path());
        storage.load().unwrap();
        let model = SpeechModel::Silero62;
        let dest = storage.models().join(model.filename().unwrap());
        std::fs::write(&dest, b"prior").unwrap();
        for mode in 0..3 {
            let err = install_with(
                &storage,
                model,
                |_, _| mode != 1,
                |url, tmp, total, _| {
                    assert!(url.starts_with(
                        "https://huggingface.co/handy-computer/silero-vad-v6.2-gguf/resolve/"
                    ));
                    std::fs::File::create(tmp)?.set_len(total)?;
                    if mode == 0 {
                        return Err(CoreError::DownloadFailed);
                    }
                    Ok(())
                },
            )
            .unwrap_err();
            assert!(matches!(
                (mode, err),
                (0, CoreError::DownloadFailed)
                    | (1, CoreError::DownloadCancelled)
                    | (2, CoreError::InvalidModel)
            ));
            assert_eq!(std::fs::read(&dest).unwrap(), b"prior");
            assert_eq!(std::fs::read_dir(storage.models()).unwrap().count(), 1);
        }
    }
}
