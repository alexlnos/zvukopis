use crate::CoreError;
use crate::{Library, Recording, Result};
use directories::ProjectDirs;
use sha2::{Digest, Sha256};
use std::fs;
use std::io::{Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use uuid::Uuid;

#[derive(Clone, Debug)]
pub struct Storage {
    root: PathBuf,
    // Clones used by the same serialized writer share the last committed
    // revision. Independently opened stores must reload after a conflict.
    revision: Arc<Mutex<Option<[u8; 32]>>>,
}
impl Default for Storage {
    fn default() -> Self {
        let root = ProjectDirs::from("ru", "zvukopis", "Zvukopis")
            .map(|dirs| dirs.data_dir().to_path_buf())
            .unwrap_or_else(|| PathBuf::from(".zvukopis"));
        Self::new(root)
    }
}
impl Storage {
    pub fn new(root: impl Into<PathBuf>) -> Self {
        Self {
            root: root.into(),
            revision: Default::default(),
        }
    }
    pub fn root(&self) -> &Path {
        &self.root
    }
    pub fn models(&self) -> PathBuf {
        self.root.join("Models")
    }
    pub fn folder(&self, id: Uuid) -> PathBuf {
        self.root
            .join("Media")
            .join(id.hyphenated().to_string().to_uppercase())
    }
    pub fn wave(&self, id: Uuid) -> PathBuf {
        self.folder(id).join("wave.bin")
    }
    pub fn save_wave(&self, id: Uuid, peaks: &[u8]) -> Result<()> {
        let destination = self.wave(id);
        let parent = destination
            .parent()
            .ok_or(CoreError::InvalidArgument("wave parent"))?;
        private_dir(parent)?;
        let temp = parent.join(format!(".wave-{}.tmp", Uuid::new_v4()));
        let result = (|| -> Result<()> {
            let mut file = fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&temp)?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                file.set_permissions(fs::Permissions::from_mode(0o600))?;
            }
            file.write_all(peaks)?;
            file.sync_all()?;
            drop(file);
            atomic_replace(&temp, &destination)?;
            Ok(())
        })();
        if result.is_err() {
            let _ = fs::remove_file(temp);
        }
        result
    }
    pub fn index(&self) -> PathBuf {
        self.root.join("Library.json")
    }
    pub fn copy(&self, record: &Recording) -> Option<PathBuf> {
        let media = record.media.as_ref()?;
        let name = Path::new(&media.filename).file_name()?.to_str()?;
        (name == media.filename && name.starts_with("media."))
            .then(|| self.folder(record.id).join(name))
    }
    pub fn load(&self) -> Result<Library> {
        private_dir(&self.models())?;
        let mut revision = self.revision.lock().map_err(|_| CoreError::StaleLibrary)?;
        let bytes = match fs::read(self.index()) {
            Ok(bytes) => bytes,
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                *revision = None;
                return Ok(Library::default());
            }
            Err(e) => return Err(e.into()),
        };
        let mut library: Library = serde_json::from_slice(&bytes)?;
        *revision = Some(Sha256::digest(&bytes).into());
        for record in &mut library.recordings {
            if record.status.is_working() {
                record.status = crate::Stage::Queued;
            }
        }
        Ok(library)
    }
    /// Same-filesystem temporary file + fsync + rename. Never truncate the
    /// existing index before its replacement has been completely serialized.
    pub fn save(&self, library: &Library) -> Result<()> {
        private_dir(&self.models())?;
        let bytes = serde_json::to_vec(library)?;
        let path = self.index();
        let mut revision = self.revision.lock().map_err(|_| CoreError::StaleLibrary)?;
        // Lock a stable sidecar: an exclusive lock on Library.json itself
        // would be lost when the file is atomically replaced.
        let lock = exclusive_lock(&self.root.join(".library.lock"))?;
        let actual = match fs::read(&path) {
            Ok(raw) => Some(Sha256::digest(&raw).into()),
            Err(e) if e.kind() == std::io::ErrorKind::NotFound => None,
            Err(e) => return Err(e.into()),
        };
        if *revision != actual {
            return Err(CoreError::StaleLibrary);
        }
        let temp = self.root.join(format!(".Library-{}.json", Uuid::new_v4()));
        let result = (|| -> Result<()> {
            let mut file = fs::OpenOptions::new()
                .write(true)
                .create_new(true)
                .open(&temp)?;
            #[cfg(unix)]
            {
                use std::os::unix::fs::PermissionsExt;
                file.set_permissions(fs::Permissions::from_mode(0o600))?;
            }
            file.write_all(&bytes)?;
            file.sync_all()?;
            drop(file);
            atomic_replace(&temp, &path)?;
            *revision = Some(Sha256::digest(&bytes).into());
            Ok(())
        })();
        drop(lock);
        if result.is_err() {
            let _ = fs::remove_file(temp);
        }
        result
    }
    pub fn checksum(path: &Path) -> Result<String> {
        let mut file = fs::File::open(path)?;
        let mut hash = Sha256::new();
        let mut buffer = vec![0; 1024 * 1024];
        loop {
            let count = file.read(&mut buffer)?;
            if count == 0 {
                break;
            }
            hash.update(&buffer[..count]);
        }
        Ok(format!("{:x}", hash.finalize()))
    }
}

#[cfg(feature = "asr")]
pub(crate) fn private_json(path: &Path, value: &impl serde::Serialize) -> Result<()> {
    let parent = path.parent().ok_or(CoreError::InvalidArgument("parent"))?;
    private_dir(parent)?;
    let mut temp = tempfile::NamedTempFile::new_in(parent)?;
    serde_json::to_writer(&mut temp, value)?;
    temp.as_file().sync_all()?;
    atomic_replace(temp.path(), path)
}

pub(crate) fn private_dir(path: &Path) -> Result<()> {
    let mut builder = fs::DirBuilder::new();
    #[cfg(unix)]
    {
        use std::os::unix::fs::DirBuilderExt;
        builder.mode(0o700);
    }
    builder.recursive(true).create(path)?;
    Ok(())
}

pub(crate) fn exclusive_lock(path: &Path) -> Result<fs::File> {
    let handle = fs::OpenOptions::new()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .open(path)?;
    handle.lock()?;
    Ok(handle)
}

#[cfg(windows)]
pub(crate) fn atomic_replace(temp: &Path, destination: &Path) -> Result<()> {
    use std::ffi::OsStr;
    use std::os::windows::ffi::OsStrExt;
    use std::os::windows::raw::HANDLE;
    #[link(name = "kernel32")]
    unsafe extern "system" {
        fn MoveFileExW(existing: *const u16, replacement: *const u16, flags: u32) -> i32;
        fn FlushFileBuffers(handle: HANDLE) -> i32;
        fn CreateFileW(
            name: *const u16,
            access: u32,
            share: u32,
            security: *mut core::ffi::c_void,
            disposition: u32,
            flags: u32,
            template: HANDLE,
        ) -> HANDLE;
        fn CloseHandle(handle: HANDLE) -> i32;
    }
    fn wide(path: &Path) -> Vec<u16> {
        OsStr::new(path).encode_wide().chain([0]).collect()
    }
    // REPLACE_EXISTING | WRITE_THROUGH. Both paths are absolute local paths
    // chosen by Storage, not data read from a recording.
    if unsafe { MoveFileExW(wide(temp).as_ptr(), wide(destination).as_ptr(), 0x1 | 0x8) } == 0 {
        return Err(CoreError::Io(std::io::Error::last_os_error()));
    }
    let handle = unsafe {
        CreateFileW(
            wide(destination.parent().unwrap()).as_ptr(),
            0x40000000,
            3,
            std::ptr::null_mut(),
            3,
            0x02000000,
            std::ptr::null_mut(),
        )
    };
    if handle != -1isize as HANDLE {
        unsafe {
            FlushFileBuffers(handle);
            CloseHandle(handle);
        }
    }
    Ok(())
}

#[cfg(not(windows))]
pub(crate) fn atomic_replace(temp: &Path, destination: &Path) -> Result<()> {
    fs::rename(temp, destination)?;
    if let Ok(directory) = fs::File::open(destination.parent().unwrap()) {
        let _ = directory.sync_all();
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn preserves_valid_index_on_serialization_failure() {
        let dir = tempfile::tempdir().unwrap();
        let store = Storage::new(dir.path());
        let mut library = Library::default();
        library.projects.push(crate::Project {
            id: Uuid::new_v4(),
            name: "Test".into(),
            color: 0,
            extra: Default::default(),
        });
        store.save(&library).unwrap();
        let before = fs::read(store.index()).unwrap();
        library.recordings.push(Recording::new("broken".into()));
        library.recordings[0].created = f64::NAN;
        assert!(store.save(&library).is_err());
        assert_eq!(fs::read(store.index()).unwrap(), before);
    }
    #[test]
    fn concurrent_writers_cannot_replace_newer_changes() {
        let dir = tempfile::tempdir().unwrap();
        let a = Storage::new(dir.path());
        let b = Storage::new(dir.path());
        let mut l = a.load().unwrap();
        let stale = b.load().unwrap();
        l.initialized = true;
        a.clone().save(&l).unwrap();
        assert!(matches!(b.save(&stale), Err(CoreError::StaleLibrary)));
        assert!(b.load().unwrap().initialized);
        a.save(&l).unwrap();
        fs::write(a.index(), b"broken").unwrap();
        assert!(matches!(a.save(&l), Err(CoreError::StaleLibrary)));
        assert_eq!(fs::read(a.index()).unwrap(), b"broken");
    }
    #[test]
    fn rejects_path_traversal_in_managed_filename() {
        let mut record = Recording::new("demo.mp4".into());
        record.media = Some(
            serde_json::from_value(serde_json::json!({
                "filename":"../../other.mp4","video":true,"duration":1.0,"compressed":false,
                "extraTracks":false,"original":{"volume":1,"inode":1,"size":1,"modified":0.0},
                "copy":{"volume":1,"inode":1,"size":1,"modified":0.0},
                "originalDigest":"","copyDigest":""
            }))
            .unwrap(),
        );
        assert!(Storage::new("test").copy(&record).is_none());
    }
    #[test]
    fn wave_is_saved_atomically() {
        let dir = tempfile::tempdir().unwrap();
        let store = Storage::new(dir.path());
        let id = Uuid::new_v4();
        store.save_wave(id, &[1, 3, 7, 15]).unwrap();
        assert_eq!(fs::read(store.wave(id)).unwrap(), [1, 3, 7, 15]);
        #[cfg(unix)]
        {
            use std::os::unix::fs::PermissionsExt;
            assert_eq!(
                fs::metadata(store.wave(id)).unwrap().permissions().mode() & 0o777,
                0o600
            );
        }
    }
}
