//! The running app stages an authenticated local release in a separate
//! process. Only an explicit second confirmation after staging permits a swap.
use serde_json::json;
use std::fs::{self, File, OpenOptions};
use std::io::{self, BufRead, BufReader, Write};
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Stdio};
use std::time::Duration;
use tempfile::{NamedTempFile, TempDir};
use uuid::Uuid;
use zvuk_core::{Storage, desktop};

const READY: &str = "ZVUKOPIS_READY";
const PROBE: &str = "ZVUKOPIS_UPDATE_PROBE";
const BASE: &str = "ZVUKOPIS_DEB_LAUNCHER";
const HELPER: &str = "--prepare-update";
const LIMIT: Duration = Duration::from_secs(90);
fn invalid() -> io::Error {
    io::Error::other("invalid update")
}
fn sync(folder: &Path) -> io::Result<()> {
    File::open(folder)?.sync_all()
}
fn put(path: &Path, bytes: &[u8]) -> io::Result<()> {
    let dir = path.parent().ok_or_else(invalid)?;
    let mut temp = NamedTempFile::new_in(dir)?;
    temp.write_all(bytes)?;
    temp.as_file().sync_all()?;
    temp.persist(path)?;
    sync(dir)
}
fn archive(root: &Path) -> PathBuf {
    root.join("Updates/linux")
}

/// Extract only the signed, privately staged DEB. The package manager's
/// files and database are never modified. No maintainer scripts run.
fn unpack(slot: &Path, target: &Path) -> io::Result<PathBuf> {
    if !Command::new("/usr/bin/dpkg-deb")
        .arg("--extract")
        .arg(slot.join("payload.deb"))
        .arg(target)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .status()?
        .success()
    {
        return Err(invalid());
    }
    let bin = target.join("usr/lib/zvukopis/zvukopis-linux");
    if !bin.symlink_metadata()?.is_file()
        || !bin
            .with_file_name("zvuk-worker")
            .symlink_metadata()?
            .is_file()
    {
        return Err(invalid());
    }
    Ok(bin)
}
fn selected(dir: &Path) -> io::Result<PathBuf> {
    let id = fs::read_to_string(dir.join("current"))?;
    let slot = dir.join(Uuid::parse_str(&id).map_err(|_| invalid())?.to_string());
    if !slot.symlink_metadata()?.is_dir() {
        return Err(invalid());
    }
    Ok(slot)
}
fn boot_deb(dir: &Path, base: &Path) -> io::Result<i32> {
    let slot = selected(dir)?;
    // Verify a private snapshot. No executable is trusted just because it
    // was present in the data directory before this launch.
    let run = tempfile::tempdir_in(dir)?;
    for name in ["manifest.json", "payload.deb"] {
        let file = slot.join(name);
        if !file.symlink_metadata()?.is_file() || file.metadata()?.len() > 1_073_741_824 {
            return Err(invalid());
        }
        fs::copy(file, run.path().join(name))?;
    }
    desktop::verified_deb_slot(run.path()).map_err(|_| invalid())?;
    let bin = unpack(run.path(), run.path())?;
    let status = Command::new(bin)
        .env(BASE, base)
        .args(std::env::args_os().skip(1))
        .status()?;
    Ok(status.code().unwrap_or(1))
}

struct Receipt {
    version: String,
    file: PathBuf,
    hash: String,
    manifest: String,
}
impl Receipt {
    fn check(store: &Storage, version: String, image: bool) -> io::Result<Self> {
        let data = desktop::run(
            store,
            "install_update",
            json!({
                "confirmed":true,"version":version,"appimage":image,"receipt":true
            }),
        )
        .map_err(|_| invalid())?;
        let get = |key: &str| data[key].as_str().map(str::to_owned).ok_or_else(invalid);
        Ok(Self {
            version,
            file: get("path")?.into(),
            hash: get("sha256")?,
            manifest: get("manifest")?,
        })
    }
    fn copy(&self, file: &mut NamedTempFile) -> io::Result<()> {
        io::copy(&mut File::open(&self.file)?, file)?;
        file.as_file().sync_all()?;
        if Storage::checksum(file.path()).map_err(|_| invalid())? != self.hash {
            return Err(invalid());
        }
        Ok(())
    }
}

enum Plan {
    Image {
        live: PathBuf,
        stage: tempfile::TempPath,
        identity: String,
    },
    Deb {
        base: PathBuf,
        slot: TempDir,
        extracted: TempDir,
        bin: PathBuf,
    },
}
impl Plan {
    fn image(live: PathBuf, receipt: &Receipt) -> io::Result<Self> {
        if !live.is_absolute() || !live.symlink_metadata()?.is_file() {
            return Err(invalid());
        }
        let mut stage = NamedTempFile::new_in(live.parent().ok_or_else(invalid)?)?;
        receipt.copy(&mut stage)?;
        stage
            .as_file()
            .set_permissions(fs::Permissions::from_mode(0o700))?;
        stage.as_file().sync_all()?;
        let identity = Storage::checksum(&live).map_err(|_| invalid())?;
        Ok(Self::Image {
            live,
            stage: stage.into_temp_path(),
            identity,
        })
    }
    fn deb(dir: &Path, base: PathBuf, receipt: &Receipt) -> io::Result<Self> {
        let slot = tempfile::tempdir_in(dir)?;
        let mut copy = NamedTempFile::new_in(slot.path())?;
        receipt.copy(&mut copy)?;
        copy.persist(slot.path().join("payload.deb"))?;
        put(
            &slot.path().join("manifest.json"),
            receipt.manifest.as_bytes(),
        )?;
        let extracted = tempfile::tempdir_in(dir)?;
        let bin = unpack(slot.path(), extracted.path())?;
        Ok(Self::Deb {
            base,
            slot,
            extracted,
            bin,
        })
    }
    fn activate(self, dir: &Path, version: &str, lock: File) -> io::Result<()> {
        match self {
            Self::Image {
                live,
                stage,
                identity,
            } => {
                if Storage::checksum(&live).map_err(|_| invalid())? != identity {
                    return Err(invalid());
                }
                let parent = live.parent().ok_or_else(invalid)?;
                let backup = parent.join(format!(".zvukopis-{}.previous.AppImage", Uuid::new_v4()));
                if fs::hard_link(&live, &backup).is_err()
                    || sync(parent).is_err()
                    || stage.persist(&live).is_err()
                {
                    // Installation failed before replacing the old executable.
                    return restart(&live);
                }
                if sync(parent).is_ok() && launch(&live, None, version).is_ok() {
                    return Ok(());
                }
                fs::rename(backup, &live)?;
                sync(parent)?;
                restart(&live)
            }
            Self::Deb {
                base,
                slot,
                extracted,
                bin,
            } => {
                let id = Uuid::new_v4().to_string();
                let destination = dir.join(&id);
                if fs::rename(slot.path(), &destination).is_err() || sync(dir).is_err() {
                    return restart(&base);
                }
                match launch(&bin, Some(&base), version) {
                    Ok(mut app) => {
                        let result = put(&dir.join("current"), id.as_bytes());
                        // Keep this private runtime for the lifetime of the new app.
                        drop(lock);
                        let _ = app.wait();
                        drop(extracted);
                        result
                    }
                    Err(_) => {
                        // The previous pointer was never touched.
                        let _ = fs::remove_dir_all(destination);
                        restart(&base)
                    }
                }
            }
        }
    }
}

fn clean(command: &mut Command) {
    // The previous AppImage mount goes away on exit. Do not make its
    // private loaders, libraries or GTK plug-ins visible to the replacement.
    if let Some(old) = std::env::var_os("APPDIR") {
        let old = PathBuf::from(old);
        for var in ["PATH", "XDG_DATA_DIRS", "LD_LIBRARY_PATH"] {
            if let Some(value) = std::env::var_os(var)
                && let Ok(paths) = std::env::join_paths(
                    std::env::split_paths(&value).filter(|p| !p.starts_with(&old)),
                )
            {
                command.env(var, paths);
            }
        }
        for key in [
            "APPDIR",
            "APPIMAGE",
            "ARGV0",
            "OWD",
            "GSETTINGS_SCHEMA_DIR",
            "GI_TYPELIB_PATH",
            "GTK_PATH",
            "GST_PLUGIN_SYSTEM_PATH_1_0",
            "GST_PLUGIN_SCANNER",
            "PIPEWIRE_MODULE_DIR",
            "SPA_PLUGIN_DIR",
        ] {
            command.env_remove(key);
        }
    }
    command
        .env_remove(BASE)
        .env_remove(PROBE)
        .env_remove("ZVUKOPIS_ROLLBACK");
}
fn restart(base: &Path) -> io::Result<()> {
    let mut cmd = Command::new(base);
    clean(&mut cmd);
    cmd.env("ZVUKOPIS_ROLLBACK", "1")
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .spawn()?;
    Ok(())
}
fn expect(child: &mut Child, line: String, timeout: Duration) -> io::Result<()> {
    let out = child.stdout.take().ok_or_else(invalid)?;
    let (tx, rx) = std::sync::mpsc::sync_channel(1);
    std::thread::spawn(move || {
        let mut reader = BufReader::new(out);
        let mut text = String::new();
        while let Ok(n) = reader.read_line(&mut text) {
            if n == 0 {
                break;
            }
            if text.trim() == line {
                let _ = tx.send(());
                break;
            }
            text.clear();
        }
    });
    rx.recv_timeout(timeout).map_err(|_| invalid())?;
    if child.try_wait()?.is_some() {
        return Err(invalid());
    }
    Ok(())
}
fn launch(exe: &Path, base: Option<&Path>, version: &str) -> io::Result<Child> {
    let mut cmd = Command::new(exe);
    clean(&mut cmd);
    if let Some(base) = base {
        cmd.env(BASE, base);
    }
    let mut child = cmd
        .env(PROBE, "1")
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .spawn()?;
    if let Err(error) = expect(&mut child, format!("{READY} {version}"), LIMIT) {
        // A stalled first launch can still become a working session. Never
        // remove its files or replace it underneath an open recording.
        child.wait()?;
        return Err(error);
    }
    Ok(child)
}
/// The original UI can cancel by closing the pipe, including when the
/// recording state changed between checking the package and staging it.
pub struct Pending(Option<Child>);
impl Drop for Pending {
    fn drop(&mut self) {
        // Closing the pipe without COMMIT cancels the prepared transaction.
        if let Some(mut helper) = self.0.take() {
            helper.stdin.take();
            std::thread::spawn(move || {
                let _ = helper.wait();
            });
        }
    }
}
impl Pending {
    pub fn prepare(version: &str) -> io::Result<Self> {
        let helper = Command::new(std::env::current_exe()?)
            .args([HELPER, version])
            .env_remove(PROBE)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()?;
        let mut pending = Self(Some(helper));
        expect(
            pending.0.as_mut().ok_or_else(invalid)?,
            "STAGED".to_string(),
            LIMIT,
        )?;
        Ok(pending)
    }
    pub fn confirm(mut self) -> io::Result<()> {
        self.0
            .as_mut()
            .ok_or_else(invalid)?
            .stdin
            .take()
            .ok_or_else(invalid)?
            .write_all(b"COMMIT\n")
    }
}
fn parent_pid() -> io::Result<u32> {
    fs::read_to_string("/proc/self/status")?
        .lines()
        .find_map(|s| s.strip_prefix("PPid:"))
        .and_then(|s| s.trim().parse().ok())
        .ok_or_else(invalid)
}
fn supervise(version: String) -> io::Result<()> {
    let parent = parent_pid()?;
    let store = Storage::default();
    let dir = archive(store.root());
    fs::create_dir_all(&dir)?;
    let lock = OpenOptions::new()
        .create(true)
        .truncate(false)
        .write(true)
        .open(dir.join(".install.lock"))?;
    lock.try_lock().map_err(|_| invalid())?;
    let image = std::env::var_os("APPIMAGE");
    let receipt = Receipt::check(&store, version, image.is_some())?;
    let plan = if let Some(path) = image {
        Plan::image(path.into(), &receipt)?
    } else {
        let exe = std::env::current_exe()?;
        let base = std::env::var_os(BASE).map(PathBuf::from).unwrap_or(exe);
        Plan::deb(&dir, base, &receipt)?
    };
    println!("STAGED");
    io::stdout().flush()?;
    let mut reply = String::new();
    io::stdin().read_line(&mut reply)?;
    if reply != "COMMIT\n" {
        return Ok(());
    }
    // Wait until the current process has released its unique GTK bus name.
    for _ in 0..200 {
        if parent_pid()? != parent {
            return plan.activate(&dir, &receipt.version, lock);
        }
        std::thread::sleep(Duration::from_millis(50));
    }
    Err(invalid())
}
pub fn is_flatpak() -> bool {
    Path::new("/.flatpak-info").exists()
}
pub fn entry() -> Option<i32> {
    if std::env::var_os("ZVUKOPIS_LIBRARY").is_some() || is_flatpak() {
        return None;
    }
    if std::env::args_os().nth(1).as_deref() == Some(std::ffi::OsStr::new(HELPER)) {
        return Some(
            if std::env::args()
                .nth(2)
                .is_some_and(|v| supervise(v).is_ok())
            {
                0
            } else {
                1
            },
        );
    }
    if std::env::var_os(BASE).is_none() && std::env::var_os("APPIMAGE").is_none() {
        return boot_deb(
            &archive(Storage::default().root()),
            &std::env::current_exe().ok()?,
        )
        .ok();
    }
    None
}
pub fn startup(window: &adw::ApplicationWindow, valid: bool) {
    use adw::prelude::*;
    if std::env::var_os(PROBE).is_none() {
        return;
    }
    if !valid {
        if let Some(app) = window.application() {
            app.quit();
        }
        return;
    }
    let window = window.clone();
    gtk::glib::timeout_add_local_once(Duration::from_millis(600), move || {
        if window.is_mapped() {
            println!("{READY} {}", env!("CARGO_PKG_VERSION"));
            let _ = io::stdout().flush();
        } else if let Some(app) = window.application() {
            app.quit();
        }
    });
}

#[cfg(test)]
mod tests {
    use super::*;

    const GOOD: &str = "#!/bin/sh\n[ \"$ZVUKOPIS_UPDATE_PROBE\" = 1 ] || exit 2\necho ZVUKOPIS_READY 0.5.0\nsleep 0.4\n";
    const BAD: &str = "#!/bin/sh\nexit 1\n";
    fn executable(path: &Path, body: &str) {
        fs::write(path, body).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }
    fn previous(folder: &Path) -> PathBuf {
        let old = folder.join("existing launcher");
        executable(
            &old,
            &format!(
                "#!/bin/sh\n[ \"$ZVUKOPIS_ROLLBACK\" = 1 ] && touch '{}'\n",
                folder.join("restored").display()
            ),
        );
        old
    }
    fn receipt(file: PathBuf) -> Receipt {
        Receipt {
            version: "0.5.0".into(),
            hash: Storage::checksum(&file).unwrap(),
            file,
            manifest: "unsigned placeholder".into(),
        }
    }
    fn run(dir: &Path, plan: Plan) {
        let lock = File::create(dir.join(".lock")).unwrap();
        lock.try_lock().unwrap();
        plan.activate(dir, "0.5.0", lock).unwrap()
    }
    fn check_fallback(dir: &Path) {
        for _ in 0..100 {
            if dir.join("restored").exists() {
                return;
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        panic!("previous version did not start")
    }
    #[test]
    fn image_activation_checks_staged_bytes_and_restarts_previous_on_failure() {
        for ok in [false, true] {
            let temp = tempfile::tempdir().unwrap();
            let d = temp.path();
            let live = previous(d);
            let first = fs::read(&live).unwrap();
            let file = d.join("payload.AppImage");
            let next = if ok { GOOD } else { BAD };
            executable(&file, next);
            let r = receipt(file.clone());
            fs::write(&file, "modified after download").unwrap();
            assert!(Plan::image(live.clone(), &r).is_err());
            fs::write(&file, next).unwrap();
            let plan = Plan::image(live.clone(), &r).unwrap();
            run(d, plan);
            if ok {
                assert_eq!(fs::read(&live).unwrap(), GOOD.as_bytes());
                assert!(fs::read_dir(d).unwrap().flatten().any(|f| {
                    f.file_name()
                        .to_string_lossy()
                        .ends_with(".previous.AppImage")
                        && fs::read(f.path()).unwrap() == first
                }));
            } else {
                check_fallback(d);
                assert_eq!(fs::read(&live).unwrap(), first);
            }
        }
    }
    #[test]
    fn deb_activates_after_ready_only_and_preserves_index() {
        for ok in [false, true] {
            let temp = tempfile::tempdir().unwrap();
            let d = temp.path();
            let boot = previous(d);
            let old = Uuid::new_v4().to_string();
            fs::create_dir(d.join(&old)).unwrap();
            put(&d.join("current"), old.as_bytes()).unwrap();
            put(&d.join("Library.json"), b"{\"recordings\":[]}").unwrap();
            let build = d.join("pkg");
            let bin = build.join("usr/lib/zvukopis");
            fs::create_dir_all(&bin).unwrap();
            executable(&bin.join("zvukopis-linux"), if ok { GOOD } else { BAD });
            executable(&bin.join("zvuk-worker"), BAD);
            fs::create_dir(build.join("DEBIAN")).unwrap();
            fs::write(build.join("DEBIAN/control"),"Package: zvukopis\nArchitecture: amd64\nMaintainer: Test <test@example.org>\nVersion: 0.5.0\nDescription: Fixture\n").unwrap();
            let payload = d.join("package.deb");
            assert!(
                Command::new("dpkg-deb")
                    .arg("--build")
                    .arg(build)
                    .arg(&payload)
                    .stdout(Stdio::null())
                    .status()
                    .unwrap()
                    .success()
            );
            let plan = Plan::deb(d, boot.clone(), &receipt(payload)).unwrap();
            run(d, plan);
            if ok {
                assert_ne!(selected(d).unwrap(), d.join(&old));
                // A forged slot cannot be selected by the production launcher.
                assert!(boot_deb(d, &boot).is_err());
            } else {
                check_fallback(d);
                assert_eq!(selected(d).unwrap(), d.join(&old));
            }
            assert_eq!(
                fs::read(d.join("Library.json")).unwrap(),
                b"{\"recordings\":[]}"
            );
        }
    }
}
