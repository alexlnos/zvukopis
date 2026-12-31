use super::*;
use serde_json::{Value, json};
use std::path::{Path, PathBuf};
use zvuk_core::{Library, MediaInfo};

const CHANGED: &str = "Файлы записи изменились. Проверьте оригинал и копию ещё раз.";
const ERROR: &str = "Не удалось переместить оригинал в Корзину.";

#[derive(Clone)]
struct Snapshot {
    id: Uuid,
    source: PathBuf,
    media: MediaInfo,
    moved: bool,
}

impl Snapshot {
    fn from(r: &Recording) -> Option<Self> {
        if r.capture.is_some() || r.status != Stage::Ready {
            return None;
        }
        Some(Self {
            id: r.id,
            source: r.source.clone(),
            media: r.media.clone()?,
            moved: r.original_moved,
        })
    }
    fn current<'a>(&self, lib: &'a mut Library) -> Result<&'a mut Recording, String> {
        lib.recordings
            .iter_mut()
            .find(|r| {
                r.id == self.id
                    && r.status == Stage::Ready
                    && r.capture.is_none()
                    && r.original_moved == self.moved
                    && r.source == self.source
                    && r.media.as_ref() == Some(&self.media)
            })
            .ok_or_else(|| CHANGED.into())
    }
}

fn size(v: &Value) -> String {
    glib::format_size(v.as_u64().unwrap_or_default()).to_string()
}

pub(super) fn folder_button(path: impl AsRef<Path>, label: &str) -> gtk::Button {
    let button = gtk::Button::with_label(tr(label));
    let file = gio::File::for_path(path);
    button.connect_clicked(move |button| {
        let parent = button.root().and_downcast::<gtk::Window>();
        let file = gtk::FileLauncher::new(Some(&file));
        glib::spawn_future_local(async move {
            if file
                .open_containing_folder_future(parent.as_ref())
                .await
                .is_err()
            {
                let dialog = adw::AlertDialog::new(Some(tr("Не удалось открыть папку.")), None);
                dialog.add_response("ok", "OK");
                dialog.present(parent.as_ref());
            }
        });
    });
    button
}

fn block(title: &str, path: &str, details: String) -> gtk::Box {
    let panel = gtk::Box::new(gtk::Orientation::Vertical, 4);
    let label = gtk::Label::new(Some(tr(title)));
    label.set_xalign(0.);
    label.add_css_class("heading");
    panel.append(&label);
    let file = gtk::Label::new(Some(path));
    file.set_xalign(0.);
    file.set_selectable(true);
    file.set_focusable(false);
    file.set_wrap(true);
    file.set_wrap_mode(gtk::pango::WrapMode::WordChar);
    file.set_max_width_chars(44);
    panel.append(&file);
    let summary = gtk::Label::new(Some(&details));
    summary.set_xalign(0.);
    summary.set_wrap(true);
    summary.set_max_width_chars(44);
    summary.add_css_class("secondary");
    panel.append(&summary);
    panel
}

impl LibraryController {
    pub(super) fn source_info(self: &Rc<Self>, id: Uuid) {
        let snapshot = self
            .state
            .library
            .borrow()
            .recordings
            .iter()
            .find(|r| r.id == id)
            .and_then(Snapshot::from);
        let Some(item) = snapshot else { return };
        self.inspect_source(item, false);
    }

    fn source_progress(&self, text: &str, stop: Option<&gtk::Button>) -> Option<adw::Window> {
        let parent = self.content.root().and_downcast::<gtk::Window>()?;
        let window = adw::Window::builder()
            .transient_for(&parent)
            .modal(true)
            .deletable(false)
            .resizable(false)
            .title(tr(text))
            .default_width(364)
            .build();
        let panel = gtk::Box::new(gtk::Orientation::Vertical, 14);
        panel.set_margin_top(22);
        panel.set_margin_bottom(22);
        panel.append(&gtk::Spinner::builder().spinning(true).build());
        panel.append(&gtk::Label::new(Some(tr(text))));
        if let Some(stop) = stop {
            stop.set_halign(gtk::Align::Center);
            panel.append(stop);
        }
        window.set_content(Some(&panel));
        window.present();
        Some(window)
    }

    fn reserve_source(&self, id: Uuid) -> bool {
        if self.busy_files.borrow_mut().insert(id) {
            return true;
        }
        self.show_error(tr("Дождитесь завершения операции с файлом в другом окне."));
        false
    }

    fn inspect_source(self: &Rc<Self>, item: Snapshot, reduce: bool) {
        let id = item.id;
        let from_queue = self.preview_open.get() && !reduce;
        if reduce && self.editors.borrow().contains_key(&id) {
            self.show_error(tr("Закройте редактор этой записи и повторите действие."));
            return;
        }
        if !self.reserve_source(id) {
            return;
        }
        let (process, temp) = match crate::tools::launch_worker(self.state.storage.root()) {
            Ok(worker) => worker,
            Err(error) => {
                self.busy_files.borrow_mut().remove(&id);
                self.show_error(tr(&error));
                return;
            }
        };
        let cancel = gtk::Button::with_label(tr("Остановить"));
        let stopped = Rc::new(Cell::new(false));
        let cancel_flag = stopped.clone();
        let worker = process.clone();
        cancel.connect_clicked(move |b| {
            b.set_sensitive(false);
            cancel_flag.set(true);
            crate::tools::stop_worker(&worker);
        });
        let progress = self.source_progress(
            if reduce {
                "Уменьшение копии…"
            } else {
                "Проверка оригинала и копии…"
            },
            Some(&cancel),
        );
        let owner = self.clone();
        glib::spawn_future_local(async move {
            let action = if reduce { "reduce_copy" } else { "media_info" };
            let payload = glib::Bytes::from_owned(
                json!({"action":action,"id":id,"confirmed":reduce})
                    .to_string()
                    .into_bytes(),
            );
            let out = process.communicate_future(Some(&payload)).await;
            drop(temp);
            let lost_focus = from_queue
                && !progress.as_ref().is_some_and(|w| w.is_active())
                && !owner
                    .content
                    .root()
                    .and_downcast::<gtk::Window>()
                    .is_some_and(|w| w.is_active());
            if let Some(w) = progress {
                w.destroy();
            }
            if stopped.get() || lost_focus {
                owner.busy_files.borrow_mut().remove(&id);
                return;
            }
            let result = crate::tools::worker_reply(out.ok().and_then(|(out, _)| out));
            match result {
                Ok(info) if reduce => match serde_json::from_value::<MediaInfo>(info) {
                    Ok(media) => {
                        owner.save_source(item, Some(media));
                        return;
                    }
                    Err(_) => owner.show_error(tr(CHANGED)),
                },
                Ok(info) => owner.show_source(item, &info),
                Err(e) => owner.show_error(tr(&e)),
            }
            owner.busy_files.borrow_mut().remove(&id);
        });
    }

    fn show_source(self: &Rc<Self>, item: Snapshot, info: &Value) {
        let Some(source) = info["source"]
            .as_str()
            .filter(|s| Path::new(s) == item.source)
        else {
            self.show_error(tr(CHANGED));
            return;
        };
        let Some(copy) = info["copy"].as_str() else {
            self.show_error(tr(CHANGED));
            return;
        };
        let dialog = adw::AlertDialog::new(Some(tr("Оригинал и копия")), None);
        let panel = gtk::Box::new(gtk::Orientation::Vertical, 14);
        let state = if info["originalMoved"] == true {
            "Перемещён в Корзину"
        } else if info["originalAvailable"] != true {
            "Недоступен"
        } else if info["originalMatches"] != true {
            "Файл изменился"
        } else {
            "Проверен"
        };
        let original = block(
            "Оригинал",
            source,
            format!("{} · {}", size(&info["originalBytes"]), tr(state)),
        );
        let controls = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        if info["originalAvailable"] == true {
            controls.append(&folder_button(source, "Показать в папке"));
        }
        let trash = gtk::Button::with_label(tr("В Корзину…"));
        trash.add_css_class("error");
        trash.set_sensitive(info["canTrash"] == true);
        if info["originalMoved"] != true {
            controls.append(&trash);
        }
        original.append(&controls);
        panel.append(&original);
        panel.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
        let kind = if info["video"] == true {
            "Видео"
        } else {
            "Аудио"
        };
        let status = if info["copyMatches"] != true {
            "Копия недоступна или изменена"
        } else if info["compressed"] == true {
            "Уменьшенная копия"
        } else {
            "Проверена"
        };
        let details = format!(
            "{} · {} · {} · {}",
            tr(kind),
            zvuk_core::export::clock(item.media.duration, false),
            size(&info["copyBytes"]),
            tr(status)
        );
        let local = block("Копия в медиатеке", copy, details);
        let actions = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let folder = folder_button(copy, "Показать в папке");
        folder.set_sensitive(info["copyMatches"] == true);
        actions.append(&folder);
        let reduce = gtk::Button::with_label(tr("Уменьшить копию…"));
        reduce.set_sensitive(info["canReduce"] == true);
        actions.append(&reduce);
        local.append(&actions);
        panel.append(&local);
        if info["canTrash"] != true && info["originalMoved"] != true {
            let text = if info["extraTracks"] == true {
                "Дополнительные дорожки есть только в оригинале. Сохраните его."
            } else {
                "Перемещение недоступно, если файл изменён, недоступен или используется другой записью."
            };
            let hint = gtk::Label::new(Some(tr(text)));
            hint.set_wrap(true);
            hint.set_max_width_chars(45);
            hint.set_xalign(0.);
            hint.add_css_class("secondary");
            panel.append(&hint);
        }
        dialog.set_extra_child(Some(&panel));
        dialog.add_response("close", tr("Закрыть"));
        dialog.set_close_response("close");
        for (button, shrink) in [(reduce, true), (trash, false)] {
            let weak = Rc::downgrade(self);
            let dialog = dialog.downgrade();
            let item = item.clone();
            button.connect_clicked(move |_| {
                if let (Some(owner), Some(dialog)) = (weak.upgrade(), dialog.upgrade()) {
                    dialog.close();
                    owner.confirm_source(item.clone(), shrink);
                }
            });
        }
        dialog.present(self.content.root().as_ref());
    }

    fn confirm_source(self: &Rc<Self>, item: Snapshot, reduce: bool) {
        let (title, detail, label) = if reduce {
            (
                "Уменьшить копию?",
                "Звукопись заменит копию в медиатеке. Качество может снизиться. Оригинал останется на месте.",
                "Уменьшить",
            )
        } else {
            (
                "Переместить оригинал в Корзину?",
                "Копия останется в медиатеке. После очистки Корзины восстановить оригинал не получится.",
                "В Корзину",
            )
        };
        let dialog = adw::AlertDialog::new(
            Some(tr(title)),
            Some(&format!("{}\n\n{}", tr(detail), item.source.display())),
        );
        dialog.add_response("cancel", tr("Отмена"));
        dialog.set_close_response("cancel");
        dialog.add_response("apply", tr(label));
        dialog.set_response_appearance("apply", adw::ResponseAppearance::Destructive);
        let weak = Rc::downgrade(self);
        dialog.connect_response(Some("apply"), move |_, _| {
            if let Some(owner) = weak.upgrade() {
                if reduce {
                    owner.inspect_source(item.clone(), true)
                } else if owner.reserve_source(item.id) {
                    owner.save_source(item.clone(), None)
                }
            }
        });
        dialog.present(self.content.root().as_ref());
    }

    fn save_source(self: &Rc<Self>, item: Snapshot, new: Option<MediaInfo>) {
        let owner = self.clone();
        let root = self.state.storage.root().to_owned();
        let id = item.id;
        let progress = new
            .is_none()
            .then(|| self.source_progress("Проверка оригинала и копии…", None))
            .flatten();
        let moved = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
        let marker = moved.clone();
        glib::spawn_future_local(async move {
            while owner.state.saving.get() {
                glib::timeout_future(std::time::Duration::from_millis(60)).await;
            }
            let state = owner.state.clone();
            state.commit(
                move |lib| {
                    let r = item.current(lib)?;
                    if let Some(replacement) = new {
                        r.media = Some(replacement);
                        Ok(Some(item.media))
                    } else {
                        let path = crate::tools::invoke(
                            &root,
                            json!({"action":"verify_trash","id":id,"confirmed":true}),
                        )?;
                        if path.as_str().map(Path::new) != Some(item.source.as_path()) {
                            return Err(CHANGED.into());
                        }
                        // Only the system trash is allowed, including on removable media.
                        gio::File::for_path(&item.source)
                            .trash(None::<&gio::Cancellable>)
                            .map_err(|_| ERROR)?;
                        marker.store(true, std::sync::atomic::Ordering::Release);
                        r.original_moved = true;
                        Ok(None)
                    }
                },
                move |reply| {
                    if let Some(w) = progress {
                        w.destroy();
                    }
                    glib::spawn_future_local(async move {
                        let result = match reply {
                            Ok(Some(previous)) => {
                                let root = owner.state.storage.root().to_owned();
                                gio::spawn_blocking(move || {
                                    crate::tools::invoke(
                                        &root,
                                        json!({"action":"finish_copy","id":id,"previous":previous}),
                                    )
                                })
                                .await
                                .unwrap_or_else(|_| Err(CHANGED.into()))
                                .map(|_| ())
                            }
                            Ok(None) => Ok(()),
                            Err(_) if moved.load(std::sync::atomic::Ordering::Acquire) => Err(
                                "Оригинал в Корзине. Изменение не удалось сохранить в медиатеке."
                                    .into(),
                            ),
                            Err(e) => Err(e),
                        };
                        owner.busy_files.borrow_mut().remove(&id);
                        owner.refresh();
                        match result {
                            Ok(()) => owner.source_info(id),
                            Err(e) => owner.show_error(tr(&e)),
                        }
                    });
                },
            );
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn stale_original_copy_status_or_trash_state_blocks_changes() {
        let mut r = Recording::new(PathBuf::from("/test/in.wav"));
        let identity = zvuk_core::FileIdentity {
            volume: 1,
            inode: 1,
            size: 155,
            modified: 0.,
            extra: Default::default(),
        };
        r.status = Stage::Ready;
        r.media = Some(MediaInfo {
            filename: "media.wav".into(),
            video: false,
            duration: 1.,
            compressed: false,
            extra_tracks: false,
            original: identity.clone(),
            copy: zvuk_core::FileIdentity {
                inode: 2,
                ..identity
            },
            original_digest: "a".repeat(64),
            copy_digest: "a".repeat(64),
            standard_mp4: Some(false),
            extra: Default::default(),
        });
        let checked = Snapshot::from(&r).unwrap();
        let mut lib = Library {
            recordings: vec![r.clone()],
            ..Library::default()
        };
        lib.recordings[0].title = "Edited".into();
        assert_eq!(checked.current(&mut lib).unwrap().title, "Edited");
        lib.recordings[0].source = PathBuf::from("/test/other.wav");
        assert!(checked.current(&mut lib).is_err());
        lib.recordings[0] = r.clone();
        lib.recordings[0].media.as_mut().unwrap().copy.inode += 1;
        assert!(checked.current(&mut lib).is_err());
        lib.recordings[0] = r.clone();
        lib.recordings[0].original_moved = true;
        assert!(checked.current(&mut lib).is_err());
        lib.recordings[0] = r;
        lib.recordings[0].status = Stage::Queued;
        assert!(checked.current(&mut lib).is_err());
    }
}
