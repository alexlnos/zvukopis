use super::*;
use std::io;
use std::path::Path;
use zvuk_core::{Library, Storage};

fn edit_project(
    lib: &mut Library,
    id: Option<Uuid>,
    name: String,
    color: i32,
) -> Result<Uuid, String> {
    let name = name.trim().to_owned();
    if name.is_empty()
        || lib
            .projects
            .iter()
            .any(|p| Some(p.id) != id && p.name.trim().to_lowercase() == name.to_lowercase())
    {
        return Err("Укажите уникальное название проекта.".into());
    }
    let id = match id {
        Some(id) => {
            let project = lib
                .projects
                .iter_mut()
                .find(|p| p.id == id)
                .ok_or("Проект больше недоступен.")?;
            project.name = name;
            id
        }
        None => create_project(lib, name)?,
    };
    lib.projects.iter_mut().find(|p| p.id == id).unwrap().color = color.rem_euclid(8);
    Ok(id)
}

fn delete_project(lib: &mut Library, id: Uuid) -> Result<(), String> {
    let index = lib
        .projects
        .iter()
        .position(|p| p.id == id)
        .ok_or("Проект больше недоступен.")?;
    lib.projects.remove(index);
    for record in lib
        .recordings
        .iter_mut()
        .filter(|r| r.project_id == Some(id))
    {
        record.project_id = None;
    }
    Ok(())
}

fn move_record(
    lib: &mut Library,
    id: Uuid,
    title: String,
    project: Option<Uuid>,
) -> Result<(), String> {
    let title = title.trim();
    if title.is_empty() {
        return Err("Укажите название записи.".into());
    }
    if let Some(project) = project
        && !lib.projects.iter().any(|p| p.id == project)
    {
        return Err("Проект больше недоступен.".into());
    }
    let r = lib
        .recordings
        .iter_mut()
        .find(|r| r.id == id)
        .ok_or("Запись больше недоступна.")?;
    r.title = title.to_owned();
    r.project_id = project;
    Ok(())
}

fn take_record(lib: &mut Library, storage: &Storage, id: Uuid) -> Result<Recording, String> {
    let Some(i) = lib.recordings.iter().position(|r| r.id == id) else {
        return Err("Запись больше недоступна.".into());
    };
    let r = &lib.recordings[i];
    if r.status.is_working()
        || r.status == Stage::Queued
        || zvuk_core::capture::directory(storage, id)
            .join("pending.json")
            .try_exists()
            .unwrap_or(true)
    {
        return Err("Дождитесь окончания обработки записи.".into());
    }
    if lib.recordings.iter().skip(i + 1).any(|r| r.id == id) {
        return Err("В медиатеке обнаружены повторяющиеся идентификаторы.".into());
    }
    Ok(lib.recordings.remove(i))
}

// Only after committing the new index. Never derive a deletion path from the
// original URL, follow a linked Media directory, or recursively erase a folder.
fn remove_media(storage: &Storage, r: &Recording, remaining: &Library) -> io::Result<()> {
    let folder = storage.folder(r.id);
    let guard_dir = |dir: &Path| -> io::Result<bool> {
        match dir.symlink_metadata() {
            Ok(m) if m.is_dir() => Ok(true),
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(false),
            _ => Err(io::ErrorKind::InvalidData.into()),
        }
    };
    if !guard_dir(&storage.root().join("Media"))? || !guard_dir(&folder)? {
        return Ok(());
    }
    for path in [storage.copy(r), Some(storage.wave(r.id))]
        .into_iter()
        .flatten()
    {
        if (r.capture.is_none() && r.source == path)
            || remaining
                .recordings
                .iter()
                .any(|other| other.source == path)
        {
            continue;
        }
        match std::fs::remove_file(path) {
            Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e),
            _ => {}
        }
    }
    if std::fs::read_dir(&folder)?.next().is_none() {
        std::fs::remove_dir(folder)?;
    }
    Ok(())
}

struct Actions {
    pop: gtk::Popover,
    list: gtk::Box,
}
impl Actions {
    fn new() -> Self {
        let list = gtk::Box::new(gtk::Orientation::Vertical, 2);
        list.add_css_class("library-actions");
        let pop = gtk::Popover::builder().child(&list).build();
        Self { pop, list }
    }
    fn add(&self, label: &str, action: impl Fn() + 'static) {
        let button = gtk::Button::new();
        let text = gtk::Label::new(Some(tr(label)));
        text.set_xalign(0.);
        button.set_child(Some(&text));
        button.add_css_class("flat");
        if label.starts_with("Удалить") {
            button.add_css_class("error");
        }
        let weak = self.pop.downgrade();
        button.connect_clicked(move |_| {
            if let Some(pop) = weak.upgrade() {
                pop.popdown();
            }
            action();
        });
        self.list.append(&button);
    }
    fn separator(&self) {
        self.list
            .append(&gtk::Separator::new(gtk::Orientation::Horizontal));
    }
}

impl LibraryController {
    pub(super) fn record_menu(self: &Rc<Self>, id: Uuid, button: &gtk::MenuButton) {
        let library = self.state.library.borrow();
        let Some(r) = library.recordings.iter().find(|r| r.id == id) else {
            return;
        };
        let menu = Actions::new();
        let add = |label: &str, f: fn(&Rc<Self>, Uuid)| {
            let weak = Rc::downgrade(self);
            menu.add(label, move || {
                if let Some(owner) = weak.upgrade() {
                    f(&owner, id);
                }
            });
        };
        if r.media.is_some() {
            add("Быстрый просмотр", Self::preview);
            add("Открыть редактор", Self::open_record);
            add("В новом окне", Self::open_window);
            menu.separator();
        }
        if r.capture.is_none()
            && matches!(r.status, Stage::Failed | Stage::Cancelled | Stage::Draft)
        {
            add(
                if r.status == Stage::Failed {
                    "Проверить и повторить…"
                } else {
                    "Параметры записи…"
                },
                Self::configure_record,
            );
        }
        if r.capture.is_some()
            && r.media.is_some()
            && r.transcript.phrases.is_empty()
            && matches!(r.status, Stage::Ready | Stage::Failed | Stage::Cancelled)
        {
            add("Расшифровать…", Self::configure_record);
        }
        if r.status == Stage::Queued || r.status.is_working() {
            add("Отменить расшифровку", Self::cancel_import);
        }
        if r.capture.is_none() && r.media.is_some() && r.status == Stage::Ready {
            add("Оригинал и копия…", Self::source_info);
        }
        add("Название и проект…", Self::rename);
        if r.capture.is_some() && r.media.is_some() {
            add("Сохранить MP4…", |c, id| {
                c.copy_media(id, &c.content)
            });
        }
        if self.assistant.running(id, false) {
            add(
                "Остановить составление протокола",
                |c, id| c.stop_assistant(id, false),
            );
        }
        if self.assistant.running(id, true) {
            add("Остановить ответ в чате", |c, id| {
                c.stop_assistant(id, true)
            });
        }
        if r.status != Stage::Queued && !r.status.is_working() {
            menu.separator();
            add("Удалить запись…", Self::remove_record);
        }
        button.set_popover(Some(&menu.pop));
    }

    pub(super) fn project_row(self: &Rc<Self>, p: &zvuk_core::Project, count: usize) -> gtk::Box {
        let id = p.id;
        let row = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        let nav = self.nav_row(
            &p.name,
            "folder-symbolic",
            Destination::Project(id),
            count,
            p.color,
        );
        nav.set_hexpand(true);
        let menu = gtk::MenuButton::builder()
            .icon_name("view-more-symbolic")
            .valign(gtk::Align::Center)
            .tooltip_text(tr("Действия с проектом"))
            .build();
        menu.add_css_class("flat");
        menu.add_css_class("card-actions");
        let actions = Actions::new();
        let weak = Rc::downgrade(self);
        actions.add("Изменить проект…", move || {
            if let Some(owner) = weak.upgrade() {
                owner.project_dialog(Some(id));
            }
        });
        let weak = Rc::downgrade(self);
        actions.add("Удалить проект…", move || {
            if let Some(owner) = weak.upgrade() {
                owner.remove_project(id);
            }
        });
        menu.set_popover(Some(&actions.pop));
        crate::gallery::context_click(&row, &menu);
        row.append(&nav);
        row.append(&menu);
        row
    }

    pub(super) fn project_dialog(self: &Rc<Self>, id: Option<Uuid>) {
        let library = self.state.library.borrow();
        let project = library.projects.iter().find(|p| Some(p.id) == id);
        let color = project.map_or(library.projects.len() % 8, |p| {
            p.color.rem_euclid(8) as usize
        });
        let heading = if id.is_some() {
            "Изменить проект"
        } else {
            "Новый проект"
        };
        let (d, name, fields) = name_form(heading, project.map_or("", |p| &p.name), id.is_none());
        let colors = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        colors.set_halign(gtk::Align::Center);
        let choice = Rc::new(Cell::new(color as i32));
        let mut first = None;
        for i in 0..8 {
            let dot = gtk::ToggleButton::with_label("●");
            dot.set_tooltip_text(Some(&format!("{} {}", tr("Цвет"), i + 1)));
            dot.add_css_class("project-color");
            dot.add_css_class(&format!("project-{i}"));
            dot.set_group(first.as_ref());
            if i == 0 {
                first = Some(dot.clone());
            }
            dot.set_active(i == color);
            let pick = choice.clone();
            dot.connect_toggled(move |c| {
                if c.is_active() {
                    pick.set(i as i32);
                }
            });
            colors.append(&dot);
        }
        fields.append(&colors);
        let owner = self.clone();
        let input = name.clone();
        d.connect_response(Some("save"), move |_, _| {
            let name = input.text().to_string();
            let color = choice.get();
            let next = owner.clone();
            owner.state.commit(
                move |lib| edit_project(lib, id, name, color),
                move |result| match result {
                    Ok(new) if id.is_none() => next.show(Destination::Project(new)),
                    Ok(_) => next.refresh(),
                    Err(e) => next.show_error(tr(&e)),
                },
            );
        });
        d.present(self.content.root().as_ref());
        name.grab_focus();
    }

    fn remove_project(self: &Rc<Self>, id: Uuid) {
        let Some(project) = self
            .state
            .library
            .borrow()
            .projects
            .iter()
            .find(|p| p.id == id)
            .cloned()
        else {
            return;
        };
        let body = format!(
            "{}\n\n{}",
            project.name,
            tr("Записи останутся в медиатеке в разделе «Без проекта».")
        );
        let d = confirm("Удалить проект?", &body, "Удалить проект");
        let owner = self.clone();
        d.connect_response(Some("delete"), move |_, _| {
            let next = owner.clone();
            owner.state.commit(
                move |lib| delete_project(lib, id),
                move |res| match res {
                    Ok(()) => next.show(Destination::All),
                    Err(e) => next.show_error(tr(&e)),
                },
            );
        });
        d.present(self.content.root().as_ref());
    }

    fn rename(self: &Rc<Self>, id: Uuid) {
        let library = self.state.library.borrow();
        let Some(r) = library.recordings.iter().find(|r| r.id == id) else {
            return;
        };
        let (d, name, fields) = name_form("Название и проект", &r.title, false);
        let labels = gtk::StringList::new(&[tr("Без проекта")]);
        let mut ids = vec![None];
        for p in &library.projects {
            labels.append(&p.name);
            ids.push(Some(p.id));
        }
        let select = gtk::DropDown::new(Some(labels), None::<gtk::Expression>);
        select.set_selected(
            ids.iter()
                .position(|&x| x == r.project_id)
                .unwrap_or_default() as u32,
        );
        select.update_property(&[gtk::accessible::Property::Label(tr("Проект"))]);
        fields.append(&select);
        let input = name.clone();
        let owner = self.clone();
        let old = r.title.clone();
        d.connect_response(Some("save"), move |_, _| {
            let title = input.text().trim().to_owned();
            let Some(&project) = ids.get(select.selected() as usize) else {
                return;
            };
            let next = owner.clone();
            let before = old.clone();
            let previous = old.clone();
            owner.state.commit(
                move |lib| {
                    if !lib
                        .recordings
                        .iter()
                        .any(|r| r.id == id && r.title == before)
                    {
                        return Err("Название записи изменилось в другом окне.".into());
                    }
                    move_record(lib, id, title, project)
                },
                move |res| match res {
                    Ok(()) => {
                        if let Some(editor) = next.editors.borrow().get(&id) {
                            editor.external_title(&previous);
                        }
                        next.refresh();
                    }
                    Err(e) => next.show_error(tr(&e)),
                },
            );
        });
        d.present(self.content.root().as_ref());
        name.grab_focus();
    }

    fn remove_record(self: &Rc<Self>, id: Uuid) {
        let lib = self.state.library.borrow();
        let Some(r) = lib.recordings.iter().find(|r| r.id == id) else {
            return;
        };
        let warn = if r.capture.is_some() {
            "Файл встречи, расшифровка, чат и протокол будут удалены. Это может быть единственный экземпляр записи."
        } else {
            "Копия, расшифровка, чат и протокол будут удалены. Исходный файл останется на месте."
        };
        let mut body = format!("{}\n\n{}", r.title, tr(warn));
        if self.assistant.running(id, false) || self.assistant.running(id, true) {
            body.push_str("\n\n");
            body.push_str(tr("Текущие запросы по этой записи остановятся."));
        }
        let d = confirm("Удалить запись из медиатеки?", &body, "Удалить запись");
        let owner = self.clone();
        d.connect_response(Some("delete"), move |_, _| {
            if owner.busy_files.borrow().contains(&id) {
                owner.show_error(tr("Дождитесь завершения операции с файлом в другом окне."));
                return;
            }
            if owner.editors.borrow().contains_key(&id) {
                owner.show_error(tr("Сначала закройте редактор этой записи."));
                return;
            }
            let store = owner.state.storage.clone();
            let next = owner.clone();
            owner.state.commit(
                move |lib| take_record(lib, &store, id),
                move |result| {
                    let removed = match result {
                        Ok(r) => r,
                        Err(e) => {
                            next.show_error(tr(&e));
                            return;
                        }
                    };
                    next.assistant.clear(id);
                    next.positions.borrow_mut().remove(&id);
                    next.refresh();
                    let store = next.state.storage.clone();
                    let remaining = next.state.library.borrow().clone();
                    next.busy_files.borrow_mut().insert(id);
                    glib::spawn_future_local(async move {
                        let result =
                            gio::spawn_blocking(move || remove_media(&store, &removed, &remaining))
                                .await;
                        next.busy_files.borrow_mut().remove(&id);
                        if !matches!(result, Ok(Ok(()))) {
                            next.show_error(tr(
                                "Запись удалена из медиатеки, но не удалось удалить её файлы.",
                            ));
                        }
                    });
                },
            );
        });
        d.present(self.content.root().as_ref());
    }
}

fn name_form(
    title: &str,
    original: &str,
    create: bool,
) -> (adw::AlertDialog, gtk::Entry, gtk::Box) {
    let d = adw::AlertDialog::new(Some(tr(title)), None);
    let fields = gtk::Box::new(gtk::Orientation::Vertical, 12);
    let name = gtk::Entry::builder()
        .text(original)
        .placeholder_text(tr("Название"))
        .activates_default(true)
        .build();
    fields.append(&name);
    d.set_extra_child(Some(&fields));
    d.add_response("cancel", tr("Отмена"));
    d.add_response(
        "save",
        tr(if create {
            "Создать"
        } else {
            "Сохранить"
        }),
    );
    d.set_close_response("cancel");
    d.set_default_response(Some("save"));
    d.set_response_appearance("save", adw::ResponseAppearance::Suggested);
    d.set_response_enabled("save", !original.trim().is_empty());
    let weak = d.downgrade();
    name.connect_changed(move |field| {
        if let Some(d) = weak.upgrade() {
            d.set_response_enabled("save", !field.text().trim().is_empty());
        }
    });
    (d, name, fields)
}
fn confirm(title: &str, body: &str, button: &str) -> adw::AlertDialog {
    let d = adw::AlertDialog::new(Some(tr(title)), Some(body));
    d.add_response("cancel", tr("Отмена"));
    d.set_close_response("cancel");
    d.add_response("delete", tr(button));
    d.set_response_appearance("delete", adw::ResponseAppearance::Destructive);
    d
}
#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;

    #[test]
    fn moving_a_record_preserves_its_media_transcript_and_project_metadata() {
        let home = tempfile::tempdir().unwrap();
        let store = Storage::new(home.path().join("library"));
        let mut lib = store.load().unwrap();
        let id = edit_project(&mut lib, None, "  Alpha ".into(), 0).unwrap();
        let other = edit_project(&mut lib, None, "Beta".into(), 1).unwrap();
        lib.projects[0]
            .extra
            .insert("flag".into(), serde_json::json!(true));
        edit_project(&mut lib, Some(id), "Calls".into(), 5).unwrap();
        assert!(edit_project(&mut lib, Some(other), "  cALLS ".into(), 0).is_err());
        assert!(edit_project(&mut lib, Some(id), "  ".into(), 0).is_err());
        let mut r = Recording::new(home.path().join("original.wav"));
        r.project_id = Some(id);
        r.transcript
            .phrases
            .push(zvuk_core::Phrase::new(0., 1., 0, "test"));
        fs::create_dir_all(store.folder(r.id)).unwrap();
        fs::write(store.wave(r.id), b"wave").unwrap();
        lib.recordings.push(r.clone());
        assert!(move_record(&mut lib, r.id, "unrelated".into(), Some(Uuid::new_v4())).is_err());
        move_record(&mut lib, r.id, "  Revised  ".into(), Some(other)).unwrap();
        store.save(&lib).unwrap();
        let mut saved = store.load().unwrap();
        assert_eq!(saved.projects[0].extra["flag"], true);
        assert_eq!(saved.projects[0].name, "Calls");
        assert_eq!(saved.projects[0].color, 5);
        assert_eq!(saved.recordings[0].project_id, Some(other));
        delete_project(&mut saved, other).unwrap();
        store.save(&saved).unwrap();
        let final_doc = store.load().unwrap();
        assert_eq!(final_doc.projects.len(), 1);
        let row = &final_doc.recordings[0];
        assert_eq!(row.id, r.id);
        assert_eq!(row.title, "Revised");
        assert_eq!(row.transcript, r.transcript);
        assert_eq!(row.project_id, None);
        assert_eq!(fs::read(store.wave(r.id)).unwrap(), b"wave");
    }

    #[test]
    fn stale_index_and_active_recording_cannot_delete_media() {
        let home = tempfile::tempdir().unwrap();
        let original = home.path().join("original.wav");
        fs::write(&original, b"keep").unwrap();
        let store = Storage::new(home.path().join("library"));
        let other = Storage::new(store.root());
        let mut lib = store.load().unwrap();
        let mut r = Recording::new(original.clone());
        r.status = Stage::Queued;
        fs::create_dir_all(store.folder(r.id)).unwrap();
        fs::write(store.wave(r.id), b"wave").unwrap();
        lib.recordings.push(r.clone());
        assert!(take_record(&mut lib, &store, r.id).is_err());
        lib.recordings[0].status = Stage::Ready;
        store.save(&lib).unwrap();
        let mut newer = other.load().unwrap();
        newer.initialized = true;
        other.save(&newer).unwrap();
        let removed = take_record(&mut lib, &store, r.id).unwrap();
        assert!(store.save(&lib).is_err());
        assert!(store.wave(r.id).exists());
        let mut retry = store.load().unwrap();
        let _ = take_record(&mut retry, &store, r.id).unwrap();
        store.save(&retry).unwrap();
        let mut protected = Library::default();
        protected.recordings.push(Recording::new(store.wave(r.id)));
        remove_media(&store, &removed, &protected).unwrap();
        assert!(store.wave(r.id).is_file());
        remove_media(&store, &removed, &retry).unwrap();
        assert!(!store.folder(r.id).exists());
        assert_eq!(fs::read(&original).unwrap(), b"keep");
        std::os::unix::fs::symlink(home.path(), store.folder(r.id)).unwrap();
        fs::write(home.path().join("wave.bin"), b"keep").unwrap();
        assert!(remove_media(&store, &r, &retry).is_err());
        assert_eq!(fs::read(home.path().join("wave.bin")).unwrap(), b"keep");
    }
}
