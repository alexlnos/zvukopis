mod transfer;
use crate::{CoreError, Result, SpeechModel, Storage, storage};
use base64::{Engine, engine::general_purpose::STANDARD};
use ed25519_dalek::{Signature, VerifyingKey};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::{
    io::Write,
    path::Path,
    process::{Command, Stdio},
};
use uuid::Uuid;

const PUBLIC_KEY: &str = "lt7wpyeT6GRjJj81KV2N6rWLQL/1eoL5MZtfnOeaIxI=";
const RELEASES: &str = "https://github.com/alexlnos/zvukopis/releases";
const VERSION: &str = env!("CARGO_PKG_VERSION");
const BUILD: u32 = 1;

#[derive(Serialize, Deserialize, Clone, Debug)]
#[serde(default, deny_unknown_fields)]
pub struct Preferences {
    #[serde(rename = "systemLanguage")]
    pub system_language: bool,
    pub sidebar: bool,
    pub grid: bool,
    pub sort: u8,
    pub english: bool,
    pub theme: u8,
    pub diagnostics: bool,
    pub usage: bool,
    pub updates: bool,
    pub speakers: bool,
    pub follow: bool,
    pub masked: bool,
    pub notifications: bool,
    pub captions: bool,
    pub speed: f64,
}
impl Default for Preferences {
    fn default() -> Self {
        Self {
            english: false,
            system_language: false,
            sidebar: true,
            grid: true,
            sort: 0,
            theme: 0,
            diagnostics: true,
            usage: true,
            updates: true,
            speakers: false,
            follow: true,
            masked: true,
            notifications: false,
            captions: false,
            speed: 1.0,
        }
    }
}

// Early desktop builds reject unknown keys. Keep the eight common fields
// (including every privacy option) in their original file across a rollback.
// The separate view file cannot grant consent or re-enable telemetry.
const VIEW_KEYS: [&str; 7] = [
    "notifications",
    "captions",
    "speed",
    "systemLanguage",
    "sidebar",
    "grid",
    "sort",
];
const VIEW_FILE: &str = "DesktopView.json";

pub fn preferences(store: &Storage) -> Result<Preferences> {
    let mut data: Value = match std::fs::read(store.root().join("Desktop.json")) {
        Ok(b) => serde_json::from_slice(&b)?,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(Preferences::default()),
        Err(e) => return Err(e.into()),
    };
    // A combined file from an intermediate build is complete in its own right.
    if let Some(obj) = data.as_object_mut()
        && !VIEW_KEYS.iter().any(|key| obj.contains_key(*key))
    {
        match std::fs::read(store.root().join(VIEW_FILE)) {
            Ok(bytes) => {
                let view: serde_json::Map<String, Value> = serde_json::from_slice(&bytes)?;
                obj.extend(
                    view.into_iter()
                        .filter(|(k, _)| VIEW_KEYS.contains(&k.as_str())),
                );
            }
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
            Err(e) => return Err(e.into()),
        }
    }
    Ok(serde_json::from_value(data)?)
}

fn configure(store: &Storage, settings: Preferences) -> Result<()> {
    if ![0.5, 0.75, 1.0, 1.25, 1.5, 2.0].contains(&settings.speed) {
        return Err(CoreError::InvalidArgument("playback speed"));
    }
    if settings.theme > 2 || settings.sort > 2 {
        return Err(CoreError::InvalidArgument("theme"));
    }
    storage::private_dir(store.root())?;
    let _lock = storage::exclusive_lock(&store.root().join(".preferences.lock"))?;
    let mut common = json!(settings);
    let fields = common
        .as_object_mut()
        .ok_or(CoreError::InvalidArgument("settings"))?;
    let view: serde_json::Map<String, Value> = VIEW_KEYS
        .into_iter()
        .filter_map(|key| fields.remove_entry(key))
        .collect();
    // Each file is replaced atomically. Commit the common settings last so
    // a failed view write never grants a new permission or breaks an old app.
    storage::private_json(&store.root().join(VIEW_FILE), &view)?;
    storage::private_json(&store.root().join("Desktop.json"), &common)?;
    if !settings.usage {
        let _ = std::fs::remove_file(store.root().join(".usage-id"));
    }
    Ok(())
}

#[cfg(not(windows))]
pub(crate) fn curl_path() -> std::path::PathBuf {
    if let Ok(exe) = std::env::current_exe() {
        let local = exe.with_file_name("curl");
        if local.is_file() {
            return local;
        }
    }
    "/usr/bin/curl".into()
}

fn curl() -> Command {
    #[cfg(windows)]
    let mut command = {
        use std::os::windows::process::CommandExt;
        let mut cmd = Command::new(
            Path::new(&std::env::var_os("SystemRoot").unwrap_or_default())
                .join("System32/curl.exe"),
        );
        cmd.creation_flags(0x08000000);
        cmd
    };
    #[cfg(not(windows))]
    let mut command = Command::new(curl_path());
    command
        .args([
            "-q",
            "--silent",
            "--fail",
            "--proto",
            "=https",
            "--proto-redir",
            "=https",
            "--connect-timeout",
            "10",
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    command
}

fn events(store: &Storage, input: &Value) -> Result<Vec<Value>> {
    let op = match input["operation"].as_str() {
        Some(
            op @ ("startup" | "transcription" | "speakers" | "recording" | "modelInstall"
            | "minutes" | "chat" | "export"),
        ) => op,
        _ => return Err(CoreError::InvalidArgument("operation")),
    };
    let outcome = if input["success"] == true {
        "success"
    } else {
        "failed"
    };
    let mut event = json!({"schema":1,"platform":std::env::consts::OS,"version":VERSION,"build":BUILD,"operation":op,"outcome":outcome});
    let mut result = Vec::new();
    let _lock = storage::exclusive_lock(&store.root().join(".preferences.lock"))?;
    let settings = preferences(store)?;
    if settings.diagnostics {
        let mut diagnostic = event.clone();
        diagnostic["kind"] = json!("diagnostics");
        diagnostic["elapsedMS"] = json!(input["elapsed"].as_u64().unwrap_or(0).min(2592000000));
        if outcome == "failed" {
            diagnostic["failure"] = json!("other");
        }
        result.push(diagnostic);
    }
    if settings.usage {
        let path = store.root().join(".usage-id");
        let uuid = if path.try_exists()? {
            serde_json::from_slice::<Uuid>(&std::fs::read(path)?)?
        } else {
            let id = Uuid::new_v4();
            storage::private_json(&path, &id)?;
            id
        };
        event["kind"] = json!("usage");
        event["installation"] = json!(uuid);
        if op == "transcription"
            && outcome == "success"
            && let Some(seconds) = input["seconds"].as_f64()
        {
            event["audioMinutes"] = json!((seconds / 60.).ceil().clamp(0., 100000.) as u64);
        }
        result.push(event);
    }
    Ok(result)
}

fn send_metrics(store: &Storage, input: &Value) -> Result<()> {
    if cfg!(debug_assertions) || std::env::var_os("ZVUKOPIS_NO_NETWORK").is_some() {
        return Ok(());
    }
    for event in events(store, input)? {
        let kind = event["kind"].as_str().unwrap_or_default();
        let success = (|| -> Result<bool> {
            let mut child = curl()
                .args([
                    "--max-time",
                    "8",
                    "--header",
                    "Content-Type: application/json",
                    "--data-binary",
                    "@-",
                    "https://api.zvukopis.ru/v1/mac/events",
                ])
                .stdin(Stdio::piped())
                .spawn()?;
            let sent = child
                .stdin
                .take()
                .unwrap()
                .write_all(event.to_string().as_bytes());
            let result = child.wait()?;
            sent?;
            Ok(result.success())
        })()
        .unwrap_or(false);
        storage::private_json(
            &store.root().join(format!("{kind}-status.json")),
            &json!({"time":transfer::now(),"success":success}),
        )?;
    }
    Ok(())
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Envelope {
    payload: String,
    signature: String,
}
#[derive(Debug, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Release {
    version: String,
    build: u32,
    size: u64,
    sha256: String,
    target: String,
}

fn invalid() -> CoreError {
    CoreError::InvalidArgument("Подпись или контрольная сумма обновления не прошла проверку.")
}
fn ver(s: &str) -> Result<[u32; 3]> {
    s.split('.')
        .map(|x| {
            x.parse::<u32>()
                .ok()
                .filter(|n| n.to_string() == x && *n <= 999999)
                .ok_or_else(invalid)
        })
        .collect::<Result<Vec<_>>>()?
        .try_into()
        .map_err(|_| invalid())
}
fn verify(data: &[u8], target: &str, key: &VerifyingKey) -> Result<Release> {
    if data.len() > 16384 {
        return Err(invalid());
    }
    let env: Envelope = serde_json::from_slice(data)?;
    let body = STANDARD.decode(env.payload).map_err(|_| invalid())?;
    let sig = Signature::from_slice(&STANDARD.decode(env.signature).map_err(|_| invalid())?)
        .map_err(|_| invalid())?;
    key.verify_strict(&body, &sig).map_err(|_| invalid())?;
    let r: Release = serde_json::from_slice(&body)?;
    ver(&r.version)?;
    if r.target != target
        || r.size == 0
        || r.size > 1_073_741_824
        || r.build == 0
        || r.sha256.len() != 64
        || !r
            .sha256
            .bytes()
            .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'))
    {
        return Err(invalid());
    }
    Ok(r)
}

struct CachedRelease {
    release: Release,
    path: std::path::PathBuf,
    envelope: Vec<u8>,
}

// Both the offline offer and installation must validate the same manifest and file.
fn cached_release(
    manifest: &Path,
    target: &str,
    ext: &str,
    key: &VerifyingKey,
) -> Result<CachedRelease> {
    if !manifest.symlink_metadata()?.is_file() || manifest.metadata()?.len() > 16384 {
        return Err(invalid());
    }
    let envelope = std::fs::read(manifest)?;
    let release = verify(&envelope, target, key)?;
    let path = manifest.with_file_name(format!("Zvukopis-{}-{target}.{ext}", release.version));
    if ver(&release.version)? <= ver(VERSION)?
        || release.build <= BUILD
        || !path.symlink_metadata()?.is_file()
        || path.metadata()?.len() != release.size
        || Storage::checksum(&path)? != release.sha256
    {
        return Err(invalid());
    }
    Ok(CachedRelease {
        release,
        path,
        envelope,
    })
}

fn latest_offer(
    manifest: &Path,
    target: &str,
    ext: &str,
    key: &VerifyingKey,
    data: &[u8],
) -> Result<Option<Release>> {
    let release = verify(data, target, key)?;
    if ver(&release.version)? > ver(VERSION)? && release.build > BUILD {
        return Ok(Some(release));
    }
    // An authenticated "current" response supersedes any previous offer,
    // including a withdrawn release. A failed check must preserve the cache.
    let previous = cached_release(manifest, target, ext, key).ok();
    match std::fs::remove_file(manifest) {
        Ok(()) => (),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => (),
        Err(e) => return Err(e.into()),
    }
    if let Some(previous) = previous {
        // Only remove the package authenticated by the discarded manifest.
        let _ = std::fs::remove_file(previous.path);
    }
    Ok(None)
}

#[cfg(not(windows))]
fn linux_package(flatpak: bool, image: bool) -> (&'static str, &'static str) {
    // Match the existing bundle name in native/linux/scripts/package.py.
    // The sandbox takes precedence over an inherited APPIMAGE variable.
    if flatpak {
        ("linux-x64", "flatpak")
    } else if image {
        ("linux-appimage-x64", "AppImage")
    } else {
        ("linux-deb-x64", "deb")
    }
}

fn update(store: &Storage, input: &Value, install: bool) -> Result<Value> {
    #[cfg(windows)]
    let (target, ext) = ("windows-x64", "exe");
    #[cfg(not(windows))]
    let (target, ext) = linux_package(
        Path::new("/.flatpak-info").exists(),
        input["appimage"] == true,
    );
    if !cfg!(target_arch = "x86_64") {
        return Err(CoreError::Unsupported);
    }
    let folder = store.root().join("Updates");
    storage::private_dir(&folder)?;
    let manifest = folder.join(format!("{target}.json"));
    let key = VerifyingKey::from_bytes(&STANDARD.decode(PUBLIC_KEY).unwrap().try_into().unwrap())
        .map_err(|_| invalid())?;
    if !install {
        if input["automatic"] == true && !preferences(store)?.updates {
            return Ok(Value::Null);
        }
        let transfer = transfer::Transfer::begin(&folder)?;
        let cached = || cached_release(&manifest, target, ext, &key);
        let offer = |c: CachedRelease| json!({"version":c.release.version,"cached":true});
        if std::env::var_os("ZVUKOPIS_NO_NETWORK").is_some() {
            return cached()
                .map(offer)
                .map_err(|_| CoreError::InvalidArgument("Сетевые запросы отключены."));
        }
        let tmp = tempfile::NamedTempFile::new_in(&folder)?;
        let url = format!("{RELEASES}/latest/download/Zvukopis-{target}.json");
        if !curl()
            .args([
                "--location",
                "--max-filesize",
                "16384",
                "--max-time",
                "25",
                "-o",
            ])
            .arg(tmp.path())
            .arg(url)
            .status()?
            .success()
        {
            transfer.check()?;
            return cached().map(offer).map_err(|_| {
                CoreError::InvalidArgument("Подписанное обновление пока недоступно.")
            });
        }
        transfer.check()?;
        let data = std::fs::read(tmp.path())?;
        let release = latest_offer(&manifest, target, ext, &key, &data)?;
        storage::private_json(&folder.join("checked.json"), &transfer::now())?;
        let Some(release) = release else {
            return Ok(Value::Null);
        };
        let name = format!("Zvukopis-{}-{target}.{ext}", release.version);
        let url = format!("{RELEASES}/download/v{}/{name}", release.version);
        let file = tempfile::NamedTempFile::new_in(&folder)?;
        if let Ok(prior) = cached()
            && prior.envelope == data
        {
            transfer.check()?;
            return Ok(offer(prior));
        }
        match transfer.fetch(&url, file.path(), release.size) {
            Err(CoreError::DownloadFailed) => {
                transfer.check()?;
                return cached().map(offer).map_err(|_| CoreError::DownloadFailed);
            }
            result => result?,
        }
        if file.as_file().metadata()?.len() != release.size
            || Storage::checksum(file.path())? != release.sha256
        {
            return Err(invalid());
        }
        file.as_file().sync_all()?;
        transfer.check()?;
        file.persist(folder.join(name)).map_err(|e| e.error)?;
        tmp.persist(manifest).map_err(|e| e.error)?;
        return Ok(json!({"version":release.version}));
    }
    authorize_install(input, &manifest, target, ext, &key)
}

fn authorize_install(
    input: &Value,
    manifest: &Path,
    target: &str,
    ext: &str,
    key: &VerifyingKey,
) -> Result<Value> {
    if input["confirmed"] != true {
        return Err(CoreError::InvalidArgument("Подтвердите установку."));
    }
    let CachedRelease {
        release: r,
        path,
        envelope: signed_manifest,
    } = cached_release(manifest, target, ext, key)?;
    if input["version"] != r.version {
        return Err(invalid());
    }
    // The Linux installer verifies the staged copy against the authenticated
    // digest, even if the download was replaced after the initial check.
    if input["receipt"] == true {
        return Ok(
            json!({"path":path,"sha256":r.sha256,"size":r.size,"version":r.version,
            "manifest":std::str::from_utf8(&signed_manifest).map_err(|_| invalid())?}),
        );
    }
    Ok(json!(path))
}

/// A per-user DEB may supersede an older system install but never a newer
/// one. The system launcher authenticates the selected package on every boot.
pub fn verified_deb_slot(folder: &Path) -> Result<String> {
    let key = VerifyingKey::from_bytes(&STANDARD.decode(PUBLIC_KEY).unwrap().try_into().unwrap())
        .map_err(|_| invalid())?;
    let manifest = folder.join("manifest.json");
    let package = folder.join("payload.deb");
    if !manifest.symlink_metadata()?.is_file() || manifest.metadata()?.len() > 16384 {
        return Err(invalid());
    }
    let release = verify(&std::fs::read(manifest)?, "linux-deb-x64", &key)?;
    if ver(&release.version)? <= ver(VERSION)?
        || release.build <= BUILD
        || !package.symlink_metadata()?.is_file()
        || package.metadata()?.len() != release.size
        || Storage::checksum(&package)? != release.sha256
    {
        return Err(invalid());
    }
    Ok(release.version)
}

fn discover_models(store: &Storage) -> Value {
    use std::{env, path::PathBuf};
    let hub = env::var_os("HF_HUB_CACHE")
        .map(PathBuf::from)
        .or_else(|| env::var_os("HF_HOME").map(|p| PathBuf::from(p).join("hub")))
        .or_else(|| {
            directories::BaseDirs::new().map(|d| d.home_dir().join(".cache/huggingface/hub"))
        });
    let Some(root) = hub else { return json!([]) };
    let mut result = Vec::new();
    for entry in crate::models::catalog(store)
        .into_iter()
        .filter(|e| !e.installed)
    {
        let Some(file) = entry.model.filename() else {
            continue;
        };
        let path = root.join(format!(
            "models--handy-computer--{}-gguf/snapshots",
            entry.model.id()
        ));
        let Ok(snapshots) = std::fs::read_dir(path) else {
            continue;
        };
        for snap in snapshots.flatten() {
            let candidate = snap.path().join(&file);
            if candidate.is_file() && entry.model.verify(&candidate).is_ok() {
                result.push(json!({"model":entry.model,"path":candidate}));
                break;
            }
        }
    }
    Value::Array(result)
}

fn model_file(store: &Storage, input: &Value, remove: bool) -> Result<Value> {
    let model: SpeechModel = serde_json::from_value(input["model"].clone())?;
    storage::private_dir(&store.models())?;
    if remove
        && (input["confirmed"] != true
            || store
                .load()?
                .recordings
                .iter()
                .any(|r| r.status == crate::Stage::Queued || r.status.is_working()))
    {
        return Err(CoreError::InvalidArgument(
            "Подтвердите удаление и дождитесь завершения обработки.",
        ));
    }
    if model == SpeechModel::Voices && remove {
        crate::speakers::remove(store)?;
        return Ok(json!(true));
    }
    let _lock = storage::exclusive_lock(&store.models().join(".models.lock"))?;
    let file = model.filename().ok_or(CoreError::Unsupported)?;
    let dest = store.models().join(file);
    if remove {
        if !dest.symlink_metadata()?.is_file() {
            return Err(CoreError::InvalidModel);
        }
        model.verify(&dest)?;
        std::fs::remove_file(dest)?;
    } else {
        let source = Path::new(input["path"].as_str().ok_or(CoreError::InvalidModel)?);
        if !source.is_absolute()
            || !source.is_file()
            || crate::source::local_path(source.to_str().unwrap_or("")).as_deref() != Some(source)
        {
            return Err(CoreError::InvalidModel);
        }
        let mut input = std::fs::File::open(source)?;
        let size = input.metadata()?.len();
        let jit = model == SpeechModel::Silero63 && size == crate::silero63::BYTES;
        if !jit && size != model.spec().ok_or(CoreError::InvalidModel)?.0 {
            return Err(CoreError::InvalidModel);
        }
        let file = tempfile::NamedTempFile::new_in(store.models())?;
        let mut limited = std::io::Read::take(&mut input, size + 1);
        if std::io::copy(&mut limited, &mut file.as_file())? != size {
            return Err(CoreError::InvalidModel);
        }
        if jit {
            // Verify the pinned TorchScript digest before reading any tensor.
            // Conversion writes only to this private copy, never to the source.
            crate::silero63::convert(file.path())?;
        }
        model.verify(file.path())?;
        file.as_file().sync_all()?;
        file.persist(dest).map_err(|e| e.error)?;
    }
    Ok(json!(true))
}

pub fn run(store: &Storage, action: &str, mut input: Value) -> Result<Value> {
    match action {
        "find_models" => Ok(discover_models(store)),
        "desktop_status" => transfer::status(store),
        "update_control" => transfer::control(store, &input),
        "preferences" => Ok(json!(preferences(store)?)),
        "configure" => {
            configure(store, serde_json::from_value(input["settings"].take())?)?;
            Ok(json!(true))
        }
        "metric" => {
            send_metrics(store, &input)?;
            Ok(Value::Null)
        }
        "update" | "install_update" => update(store, &input, action == "install_update"),
        "local_model" | "remove_model" => model_file(store, &input, action == "remove_model"),
        _ => Err(CoreError::Unsupported),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use ed25519_dalek::{Signer, SigningKey};
    #[cfg(not(windows))]
    #[test]
    fn flatpak_uses_its_own_signed_bundle_and_checks_again_before_handoff() {
        let (target, ext) = linux_package(true, false);
        assert_eq!((target, ext), ("linux-x64", "flatpak"));
        assert_eq!(linux_package(true, true), (target, ext));
        assert_eq!(
            linux_package(false, true),
            ("linux-appimage-x64", "AppImage")
        );
        assert_eq!(linux_package(false, false), ("linux-deb-x64", "deb"));
        let dir = tempfile::tempdir().unwrap();
        let manifest = dir.path().join("linux-x64.json");
        let bundle = dir.path().join("Zvukopis-999.0.0-linux-x64.flatpak");
        std::fs::write(&bundle, b"test-bundle").unwrap();
        let signing = SigningKey::from_bytes(&[21; 32]);
        let key = signing.verifying_key();
        let body = json!({"version":"999.0.0","build":BUILD+1,"target":target,
                          "size":11,"sha256":Storage::checksum(&bundle).unwrap()})
        .to_string();
        let envelope = json!({"payload":STANDARD.encode(&body),
            "signature":STANDARD.encode(signing.sign(body.as_bytes()).to_bytes())})
        .to_string();
        std::fs::write(&manifest, &envelope).unwrap();
        assert!(
            latest_offer(&manifest, target, ext, &key, envelope.as_bytes())
                .unwrap()
                .is_some()
        );
        assert!(cached_release(&manifest, "linux-deb-x64", "deb", &key).is_err());
        let open = |version, confirmed| {
            authorize_install(
                &json!({
                    "version":version, "confirmed":confirmed
                }),
                &manifest,
                target,
                ext,
                &key,
            )
        };
        assert!(open("999.0.0", false).is_err());
        assert!(open("998.0.0", true).is_err());
        assert_eq!(open("999.0.0", true).unwrap(), json!(bundle));
        std::fs::write(&bundle, b"test-change").unwrap();
        assert!(open("999.0.0", true).is_err());
    }

    #[test]
    fn only_a_verified_current_feed_retires_a_previously_cached_offer() {
        let folder = tempfile::tempdir().unwrap();
        let target = "linux-deb-x64";
        let manifest = folder.path().join(format!("{target}.json"));
        let package = folder.path().join(format!("Zvukopis-999.0.0-{target}.deb"));
        std::fs::write(&package, b"test package").unwrap();
        let unrelated = folder.path().join("windows-x64.json");
        std::fs::write(&unrelated, b"other target").unwrap();
        let signing = SigningKey::from_bytes(&[42; 32]);
        let key = signing.verifying_key();
        let envelope = |version: &str, target: &str| {
            let body = json!({"version":version, "build":BUILD+1, "target":target,
                "size":package.metadata().unwrap().len(), "sha256":Storage::checksum(&package).unwrap()}).to_string();
            json!({"payload":STANDARD.encode(&body),"signature":STANDARD.encode(signing.sign(body.as_bytes()).to_bytes())}).to_string().into_bytes()
        };
        let newer = envelope("999.0.0", target);
        let current = envelope(VERSION, target);
        std::fs::write(&manifest, &newer).unwrap();
        let offer = |bytes: &[u8]| latest_offer(&manifest, target, "deb", &key, bytes);
        let cached = || cached_release(&manifest, target, "deb", &key);
        assert!(offer(b"no signature").is_err());
        assert!(offer(&envelope(VERSION, "windows-x64")).is_err());
        assert!(offer(&newer).unwrap().is_some());
        assert_eq!(cached().unwrap().release.version, "999.0.0");
        assert!(offer(&current).unwrap().is_none());
        assert!(!manifest.exists() && !package.exists() && cached().is_err());
        assert!(offer(&current).unwrap().is_none());
        std::fs::write(&manifest, &newer).unwrap();
        std::fs::write(&package, b"someones file").unwrap();
        assert!(offer(&current).unwrap().is_none());
        assert!(!manifest.exists() && cached().is_err());
        assert_eq!(std::fs::read(package).unwrap(), b"someones file");
        assert_eq!(std::fs::read(unrelated).unwrap(), b"other target");
    }

    #[test]
    fn local_silero_jit_must_be_verified_and_never_overwrite_the_source() {
        let dir = tempfile::tempdir().unwrap();
        let store = Storage::new(dir.path().join("library"));
        storage::private_dir(&store.models()).unwrap();
        let model = SpeechModel::Silero63;
        let source = dir.path().join("silero_vad.jit");
        let dest = store.models().join(model.filename().unwrap());
        std::fs::write(&dest, b"prior").unwrap();
        let install = |m: SpeechModel| run(&store, "local_model", json!({"model":m,"path":source}));
        for len in [
            crate::silero63::BYTES,
            crate::silero63::BYTES - 1,
            model.spec().unwrap().0,
        ] {
            std::fs::File::create(&source)
                .unwrap()
                .set_len(len)
                .unwrap();
            assert!(matches!(install(model), Err(CoreError::InvalidModel)));
            assert_eq!(source.metadata().unwrap().len(), len);
            assert_eq!(std::fs::read(&dest).unwrap(), b"prior");
        }
        if let Some(fixture) = std::env::var_os("ZV_TEST_SILERO63") {
            std::fs::copy(fixture, &source).unwrap();
            let before = Storage::checksum(&source).unwrap();
            assert!(matches!(
                install(SpeechModel::Silero62),
                Err(CoreError::InvalidModel)
            ));
            assert_eq!(install(model).unwrap(), true);
            assert_eq!(Storage::checksum(&source).unwrap(), before);
            model.verify(&dest).unwrap();
            std::fs::copy(&dest, &source).unwrap();
            assert_eq!(install(model).unwrap(), true);
            model.verify(&dest).unwrap();
        }
    }

    #[test]
    fn rejects_wrong_update_target_and_tampering() {
        let key = SigningKey::from_bytes(&[21; 32]);
        let body=json!({"version":"0.5.0","build":2,"size":10,"sha256":"a".repeat(64),"target":"linux-deb-x64"}).to_string();
        let mut envelope = json!({"payload":STANDARD.encode(&body),"signature":STANDARD.encode(key.sign(body.as_bytes()).to_bytes())});
        assert!(
            verify(
                envelope.to_string().as_bytes(),
                "linux-deb-x64",
                &key.verifying_key()
            )
            .is_ok()
        );
        assert!(
            verify(
                envelope.to_string().as_bytes(),
                "windows-x64",
                &key.verifying_key()
            )
            .is_err()
        );
        envelope["payload"] = json!(STANDARD.encode(body.replace("0.5.0", "0.6.0")));
        assert!(
            verify(
                envelope.to_string().as_bytes(),
                "linux-deb-x64",
                &key.verifying_key()
            )
            .is_err()
        );
        assert!(ver("../0.5.0").is_err());
    }
    #[test]
    fn legacy_preferences_and_playback_options() {
        let dir = tempfile::tempdir().unwrap();
        let store = Storage::new(dir.path());
        storage::private_json(&dir.path().join("Desktop.json"), &json!({"theme":1})).unwrap();
        let mut p = preferences(&store).unwrap();
        assert!(p.theme == 1 && !p.captions && !p.notifications && p.speed == 1.0);
        p.captions = true;
        p.notifications = true;
        for speed in [0.5, 0.75, 1.0, 1.25, 1.5, 2.0] {
            p.speed = speed;
            configure(&store, p.clone()).unwrap();
            assert_eq!(json!(preferences(&store).unwrap()), json!(p));
        }
        p.speed = 0.0;
        assert!(configure(&store, p).is_err());
        assert_eq!(preferences(&store).unwrap().speed, 2.0);
    }

    #[test]
    fn rollback_keeps_the_old_reader_and_user_consent_intact() {
        let dir = tempfile::tempdir().unwrap();
        let store = Storage::new(dir.path());
        let base = dir.path().join("Desktop.json");
        let view = dir.path().join(VIEW_FILE);
        let mut full = json!(Preferences::default());
        full["usage"] = json!(false);
        full["masked"] = json!(true);
        full["speed"] = json!(1.25);
        full["sort"] = json!(2);
        full["sidebar"] = json!(false);
        full["notifications"] = json!(true);
        storage::private_json(&base, &full).unwrap();
        let settings = preferences(&store).unwrap();
        assert_eq!(json!(settings), full);
        configure(&store, settings).unwrap();
        let mut old: Value = serde_json::from_slice(&std::fs::read(&base).unwrap()).unwrap();
        assert_eq!(
            old,
            json!({"english":false,"theme":0,"diagnostics":true,"usage":false,
            "updates":true,"speakers":false,"follow":true,"masked":true})
        );
        assert_eq!(json!(preferences(&store).unwrap()), full);
        // Changes in an older build must survive upgrading again.
        old["theme"] = json!(1);
        old["diagnostics"] = json!(false);
        storage::private_json(&base, &old).unwrap();
        let mut ui: Value = serde_json::from_slice(&std::fs::read(&view).unwrap()).unwrap();
        assert_eq!(ui.as_object().unwrap().len(), VIEW_KEYS.len());
        ui["usage"] = json!(true);
        ui["masked"] = json!(false);
        storage::private_json(&view, &ui).unwrap();
        full["theme"] = json!(1);
        full["diagnostics"] = json!(false);
        assert_eq!(json!(preferences(&store).unwrap()), full);
        std::fs::remove_file(base).unwrap();
        assert_eq!(
            json!(preferences(&store).unwrap()),
            json!(Preferences::default())
        );
    }

    #[test]
    fn privacy_switches_survive_reopen_and_no_extra_fields_escape() {
        let dir = tempfile::tempdir().unwrap();
        let store = Storage::new(dir.path());
        let input = json!({"operation":"startup","success":true,"title":"sensitive","path":"sensitive","key":"sensitive"});
        let defaults = events(&store, &input).unwrap();
        assert_eq!(defaults.len(), 2);
        assert!(!json!(defaults).to_string().contains("sensitive"));
        assert!(defaults[0].get("installation").is_none());
        for (usage, diagnostics) in [(true, false), (false, true), (false, false)] {
            configure(
                &store,
                Preferences {
                    usage,
                    diagnostics,
                    ..Default::default()
                },
            )
            .unwrap();
            let reopened = Storage::new(dir.path());
            assert_eq!(
                events(&reopened, &input).unwrap().len(),
                usize::from(usage) + usize::from(diagnostics)
            );
            assert_eq!(dir.path().join(".usage-id").exists(), usage);
        }
        assert!(events(&store, &json!({"operation":"arbitrary path"})).is_err());
    }
}
