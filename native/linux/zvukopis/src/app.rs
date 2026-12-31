use crate::jobs::JobQueue;
use std::cell::{Cell, RefCell};
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::Arc;
use zvuk_core::{CoreError, Library, Storage};

// Keep a translation key until the saved language has been applied. Never
// report fragments of the damaged library or expose a parser error verbatim.
fn library_problem(error: &CoreError) -> &'static str {
    use std::io::ErrorKind;
    match error {
        CoreError::InvalidData(_) => {
            "Не удалось прочитать индекс Library.json. Проверьте формат файла или восстановите резервную копию."
        }
        CoreError::Io(error) => match error.kind() {
            ErrorKind::PermissionDenied => {
                "Нет доступа к медиатеке. Проверьте права на папку и файл Library.json."
            }
            ErrorKind::StorageFull | ErrorKind::QuotaExceeded => {
                "Недостаточно места для открытия медиатеки. Освободите место на диске."
            }
            ErrorKind::ReadOnlyFilesystem => {
                "Медиатека на диске только для чтения. Проверьте возможность записи в папку."
            }
            ErrorKind::IsADirectory => {
                "Не удалось прочитать индекс Library.json. Проверьте формат файла или восстановите резервную копию."
            }
            _ => "Папка медиатеки недоступна. Проверьте путь и подключение диска.",
        },
        _ => "Не удалось открыть медиатеку",
    }
}

pub struct AppState {
    pub storage: Storage,
    pub library: RefCell<Arc<Library>>,
    pub resources: PathBuf,
    pub jobs: Rc<JobQueue>,
    pub(crate) load_error: Option<String>,
    pub saving: Cell<bool>,
}
impl AppState {
    pub fn new() -> Rc<Self> {
        let storage = std::env::var_os("ZVUKOPIS_LIBRARY")
            .map(PathBuf::from)
            .map(Storage::new)
            .unwrap_or_default();
        let resources = resource_directory();
        let (library, load_error) = match storage.load() {
            Ok(library) => (library, None),
            // Never replace a damaged or inaccessible library with an empty one.
            Err(error) => (Library::default(), Some(library_problem(&error).to_owned())),
        };
        Rc::new(Self {
            jobs: JobQueue::with_storage(&storage),
            storage,
            library: RefCell::new(Arc::new(library)),
            resources,
            load_error,
            saving: Cell::new(false),
        })
    }
    pub fn can_save(&self) -> bool {
        self.load_error.is_none()
    }
    pub fn load_error(&self) -> Option<&str> {
        self.load_error.as_deref()
    }
    // The UI owns the live library. Only a successful disk commit may publish
    // the candidate or advance the undo/redo stacks.
    pub fn commit<T: Send + 'static>(
        self: &Rc<Self>,
        edit: impl FnOnce(&mut Library) -> Result<T, String> + Send + 'static,
        done: impl FnOnce(Result<T, String>) + 'static,
    ) {
        if !self.can_save() || self.saving.replace(true) {
            done(Err(
                "Дождитесь сохранения медиатеки и повторите действие.".into()
            ));
            return;
        }
        let state = self.clone();
        let storage = self.storage.clone();
        let snapshot = Arc::clone(&self.library.borrow());
        gtk::glib::spawn_future_local(async move {
            let result = gtk::gio::spawn_blocking(move || {
                let mut candidate = (*snapshot).clone();
                let value = edit(&mut candidate)?;
                storage.save(&candidate).map_err(|e| e.to_string())?;
                Ok::<_, String>((Arc::new(candidate), value))
            })
            .await;
            state.saving.set(false);
            match result {
                Ok(Ok((saved, value))) => {
                    let previous = state.library.replace(saved);
                    gtk::gio::spawn_blocking(move || drop(previous));
                    done(Ok(value));
                }
                Ok(Err(error)) => done(Err(error)),
                Err(_) => done(Err("Не удалось сохранить медиатеку.".into())),
            }
        });
    }
}

fn resource_directory() -> PathBuf {
    if let Some(path) = std::env::var_os("ZVUKOPIS_RESOURCES") {
        return PathBuf::from(path);
    }
    if let Ok(executable) = std::env::current_exe()
        && let Some(directory) = executable.parent()
    {
        let bundled = directory.join("Resources");
        if bundled.is_dir() {
            return bundled;
        }
    }
    PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../../Resources")
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn corrupt_library_is_not_silently_replaced() {
        let dir = tempfile::tempdir().unwrap();
        let storage = Storage::new(dir.path());
        std::fs::create_dir_all(storage.models()).unwrap();
        std::fs::write(storage.index(), b"{broken").unwrap();
        let error = storage.load().unwrap_err();
        let state = Rc::new(AppState {
            storage,
            library: RefCell::default(),
            resources: dir.path().into(),
            jobs: JobQueue::with_storage(&Storage::new(dir.path())),
            load_error: Some(library_problem(&error).to_owned()),
            saving: Cell::new(false),
        });
        assert!(!state.can_save());
        assert!(state.load_error().unwrap().contains("индекс Library.json"));
        state.commit(|_| Ok(()), |result| assert!(result.is_err()));
        assert_eq!(std::fs::read(state.storage.index()).unwrap(), b"{broken");
    }

    #[test]
    fn library_io_errors_recommend_distinct_recovery_steps() {
        use std::io::ErrorKind::*;
        for (kind, hint) in [
            (PermissionDenied, "права"),
            (ReadOnlyFilesystem, "только для чтения"),
            (StorageFull, "Освободите место"),
            (QuotaExceeded, "Освободите место"),
            (NotADirectory, "Проверьте путь"),
            (IsADirectory, "индекс Library.json"),
        ] {
            let error = CoreError::Io(std::io::Error::from(kind));
            assert!(library_problem(&error).contains(hint));
        }
    }
}
