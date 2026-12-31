use super::*;
use std::fs::File;
use std::io::{Read, Write};
use std::path::Path;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use zvuk_core::Storage;

const FAILED: &str = "Не удалось сохранить файл. Проверьте свободное место и права на папку.";
const BUSY: &str = "Дождитесь завершения операции с файлом в другом окне.";

// FileDialog obtains replacement consent. Keep any previous destination intact
// until the full new file has been written, flushed and checked against the index.
fn export_copy(
    store: &Storage,
    input: &Path,
    original: Option<&Path>,
    digest: &str,
    destination: &Path,
    cancelled: &AtomicBool,
) -> Result<(), &'static str> {
    let root = store.root().canonicalize().map_err(|_| FAILED)?;
    let parent = destination
        .parent()
        .ok_or(FAILED)?
        .canonicalize()
        .map_err(|_| FAILED)?;
    if parent.starts_with(&root) {
        return Err("Выберите папку вне медиатеки Звукописи.");
    }
    let output = parent.join(destination.file_name().ok_or(FAILED)?);
    if let Some(original) = original
        && (original == output || original.canonicalize().is_ok_and(|p| p == output))
    {
        return Err("Выберите имя, отличное от оригинала.");
    }
    let overwrite = match output.symlink_metadata() {
        Ok(meta) if meta.is_file() => true,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => false,
        _ => return Err(FAILED),
    };
    if !input
        .canonicalize()
        .is_ok_and(|p| p.starts_with(root.join("Media")))
    {
        return Err("Файл записи недоступен.");
    }
    let mut from = File::open(input).map_err(|_| FAILED)?;
    let mut to = tempfile::NamedTempFile::new_in(&parent).map_err(|_| FAILED)?;
    let mut buffer = vec![0_u8; 1024 * 1024];
    while !cancelled.load(Ordering::Relaxed) {
        let n = from.read(&mut buffer).map_err(|_| FAILED)?;
        if n == 0 {
            break;
        }
        to.write_all(&buffer[..n]).map_err(|_| FAILED)?;
    }
    if cancelled.load(Ordering::Relaxed) {
        return Ok(());
    }
    to.as_file().sync_all().map_err(|_| FAILED)?;
    if !Storage::checksum(to.path())
        .map_err(|_| FAILED)?
        .eq_ignore_ascii_case(digest)
    {
        return Err("Контрольная сумма не совпадает. Копия не сохранена.");
    }
    if cancelled.load(Ordering::Relaxed) {
        return Ok(());
    }
    if overwrite {
        to.persist(output)
    } else {
        to.persist_noclobber(output)
    }
    .map_err(|_| FAILED)?;
    Ok(())
}

impl LibraryController {
    pub(crate) fn copy_media(self: &Rc<Self>, id: Uuid, widget: &impl IsA<gtk::Widget>) {
        let Some(window) = widget.root().and_downcast::<gtk::Window>() else {
            return;
        };
        let (path, original, title, digest) = {
            let lib = self.state.library.borrow();
            let Some(r) = lib.recordings.iter().find(|r| r.id == id) else {
                return;
            };
            let Some(media) = &r.media else { return };
            let Some(source) = self.state.storage.copy(r).filter(|p| p.is_file()) else {
                self.show_error(tr("Файл записи недоступен."));
                return;
            };
            (
                source,
                r.capture.is_none().then(|| r.source.clone()),
                r.title.replace('/', "_"),
                media.copy_digest.clone(),
            )
        };
        if !self.busy_files.borrow_mut().insert(id) {
            self.show_error(tr(BUSY));
            return;
        }
        let dialog = gtk::FileDialog::new();
        let ext = path.extension().and_then(|s| s.to_str()).unwrap_or("mp4");
        dialog.set_title(tr(if ext == "mp4" {
            "Сохранить MP4…"
        } else {
            "Сохранить файл записи…"
        }));
        dialog.set_initial_name(Some(&format!(
            "{}.{ext}",
            title.trim_end_matches(&format!(".{ext}"))
        )));
        let filter = gtk::FileFilter::new();
        filter.add_suffix(ext);
        filter.set_name(Some(&ext.to_uppercase()));
        let list = gio::ListStore::new::<gtk::FileFilter>();
        list.append(&filter);
        dialog.set_filters(Some(&list));
        dialog.set_default_filter(Some(&filter));
        let owner = self.clone();
        glib::spawn_future_local(async move {
            let result = dialog.save_future(Some(&window)).await;
            let error = match result {
                Err(e)
                    if e.matches(gtk::DialogError::Dismissed)
                        || e.matches(gtk::DialogError::Cancelled) =>
                {
                    None
                }
                Ok(file) if file.path().is_some() => {
                    let target = file.path().unwrap();
                    let store = owner.state.storage.clone();
                    let stop = Arc::new(AtomicBool::new(false));
                    // A short copy may finish before an AdwDialog has even
                    // mapped. A delayed transient window can be destroyed
                    // synchronously without leaving a modal grab behind.
                    let progress = adw::Window::builder()
                        .transient_for(&window)
                        .modal(true)
                        .title(tr("Сохранение копии…"))
                        .default_width(350)
                        .resizable(false)
                        .build();
                    let body = gtk::Box::new(gtk::Orientation::Vertical, 14);
                    body.set_margin_start(20);
                    body.set_margin_end(20);
                    body.set_margin_bottom(18);
                    let file_name = gtk::Label::new(Some(&title));
                    file_name.set_ellipsize(gtk::pango::EllipsizeMode::Middle);
                    file_name.set_max_width_chars(44);
                    body.append(&file_name);
                    let spinner = gtk::Spinner::builder().spinning(true).build();
                    body.append(&spinner);
                    let cancel_button = gtk::Button::with_label(tr("Отмена"));
                    let cancel = stop.clone();
                    let win = progress.downgrade();
                    cancel_button.connect_clicked(move |_| {
                        cancel.store(true, Ordering::Relaxed);
                        if let Some(win) = win.upgrade() {
                            win.set_visible(false);
                        }
                    });
                    let cancel = stop.clone();
                    progress.connect_close_request(move |_| {
                        cancel.store(true, Ordering::Relaxed);
                        glib::Propagation::Proceed
                    });
                    body.append(&cancel_button);
                    let layout = adw::ToolbarView::new();
                    layout.add_top_bar(&adw::HeaderBar::new());
                    layout.set_content(Some(&body));
                    progress.set_content(Some(&layout));
                    let win = progress.downgrade();
                    let finished = Rc::new(Cell::new(false));
                    let done = finished.clone();
                    glib::timeout_add_local_once(
                        std::time::Duration::from_millis(350),
                        move || {
                            if !done.get()
                                && let Some(w) = win.upgrade()
                            {
                                w.present();
                            }
                        },
                    );
                    let copied = gio::spawn_blocking(move || {
                        export_copy(&store, &path, original.as_deref(), &digest, &target, &stop)
                    })
                    .await;
                    finished.set(true);
                    progress.destroy();
                    match copied {
                        Ok(result) => result.err(),
                        Err(_) => Some(FAILED),
                    }
                }
                _ => Some(FAILED),
            };
            owner.busy_files.borrow_mut().remove(&id);
            if let Some(error) = error {
                let d = adw::AlertDialog::new(Some(tr("Звукопись")), Some(tr(error)));
                d.add_response("ok", "OK");
                d.present(Some(&window));
            }
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    #[test]
    fn export_is_checked_atomic_cancellable_and_outside_the_library() {
        let home = tempfile::tempdir().unwrap();
        let store = Storage::new(home.path().join("library"));
        let folder = store.folder(Uuid::new_v4());
        fs::create_dir_all(&folder).unwrap();
        let source = folder.join("media.mp4");
        fs::write(&source, b"meeting").unwrap();
        let hash = Storage::checksum(&source).unwrap();
        let target = home.path().join("export.mp4");
        fs::write(&target, b"old").unwrap();
        let flag = AtomicBool::new(false);
        let alias = home.path().join("alias-original");
        std::os::unix::fs::symlink(&target, &alias).unwrap();
        for original in [&target, &alias] {
            assert!(export_copy(&store, &source, Some(original), &hash, &target, &flag).is_err());
            assert_eq!(fs::read(&target).unwrap(), b"old");
        }
        assert!(export_copy(&store, &source, None, "wrong", &target, &flag).is_err());
        assert_eq!(fs::read(&target).unwrap(), b"old");
        flag.store(true, Ordering::Relaxed);
        export_copy(&store, &source, None, &hash, &target, &flag).unwrap();
        assert_eq!(fs::read(&target).unwrap(), b"old");
        flag.store(false, Ordering::Relaxed);
        let link = home.path().join("alias");
        std::os::unix::fs::symlink(&folder, &link).unwrap();
        assert!(
            export_copy(
                &store,
                &source,
                None,
                &hash,
                &link.join("inside.mp4"),
                &flag
            )
            .is_err()
        );
        assert!(!folder.join("inside.mp4").exists());
        export_copy(&store, &source, None, &hash, &target, &flag).unwrap();
        assert_eq!(Storage::checksum(&target).unwrap(), hash);
        assert_eq!(Storage::checksum(&source).unwrap(), hash);
    }
}
