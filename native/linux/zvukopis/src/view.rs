use crate::AppState;
use crate::editor::Editor;
use crate::gallery::{Calendar, CardData, Gallery};
use crate::preferences::{self, tr};
use adw::prelude::*;
use gtk::{gio, glib};
use std::cell::{Cell, RefCell};
use std::collections::HashMap;
use std::rc::Rc;
use uuid::Uuid;
use zvuk_core::{Recording, SpeechModel, Stage};
mod assistant_jobs;
mod imports;
mod media;
mod organize;
mod recorder;
mod source;
mod transfers;
mod tray;
mod windows;

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Destination {
    All,
    Favorites,
    Queue,
    Unassigned,
    Project(Uuid),
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum LibraryOrder {
    Date,
    Name,
    Duration,
}

pub(crate) struct LibraryController {
    state: Rc<AppState>,
    gallery: Rc<Gallery>,
    sidebar: gtk::Box,
    title: gtk::Label,
    content: gtk::Stack,
    pages: gtk::Stack,
    empty: adw::StatusPage,
    destination: Cell<Destination>,
    order: Cell<LibraryOrder>,
    query: RefCell<String>,
    editor: RefCell<Option<Rc<Editor>>>,
    editors: RefCell<HashMap<Uuid, Rc<Editor>>>,
    positions: RefCell<HashMap<Uuid, i64>>,
    preview_open: Cell<bool>,
    busy_files: RefCell<std::collections::HashSet<Uuid>>,
    assistant: assistant_jobs::AssistantJobs,
    recording: Cell<bool>,
    update_state: transfers::Update,
    tray_process: RefCell<Option<gio::Subprocess>>,
    tray_available: Cell<bool>,
    tray_quit: Cell<bool>,
    pending_exit: Cell<bool>,
    recovering: Cell<bool>,
    exit_prompt: Cell<bool>,
    recorder_button: glib::WeakRef<gtk::Button>,
    recording_controls: RefCell<Option<gio::OutputStream>>,
}
impl LibraryController {
    fn guard_playback(&self, enabled: bool) {
        crate::playback::guard(enabled);
    }

    fn settings(self: &Rc<Self>, window: &adw::ApplicationWindow) {
        let owner = Rc::downgrade(self);
        let update = owner.clone();
        preferences::show(
            &self.state,
            window,
            move || {
                if let Some(c) = owner.upgrade() {
                    c.refresh();
                }
            },
            move || {
                if let Some(c) = update.upgrade() {
                    c.update(false);
                }
            },
        );
    }

    fn ready_for_update(&self) -> bool {
        self.state.can_save()
            && !crate::models::busy()
            && !self.recording.get()
            && !self.state.saving.get()
            && self.editor.borrow().is_none()
            && !self.has_auxiliary_work()
            && !self
                .state
                .library
                .borrow()
                .recordings
                .iter()
                .any(|r| r.status == Stage::Queued || r.status.is_working())
    }
    fn update(self: &Rc<Self>, automatic: bool) {
        let flatpak = crate::updates::is_flatpak();
        let managed = flatpak
            && std::env::var_os("ZVUKOPIS_MANAGED_FLATPAK").as_deref()
                == Some(std::ffi::OsStr::new("1"));
        if automatic && !preferences::read(&self.state).updates {
            return;
        }
        let image = std::env::var_os("APPIMAGE").is_some();
        let input = serde_json::json!({"action":"update","appimage":image,"automatic":automatic});
        let weak = Rc::downgrade(self);
        let done = move |result: Result<serde_json::Value, String>, automatic: bool| {
            let Some(owner) = weak.upgrade() else { return };
            let (version, cached) = match result {
                Ok(v) if v.is_null() => {
                    if !automatic {
                        owner.show_error(tr("Установлена актуальная версия."))
                    }
                    return;
                }
                Ok(v) => (
                    v["version"].as_str().unwrap_or_default().to_string(),
                    v["cached"] == true,
                ),
                Err(e) => {
                    if !automatic {
                        owner.show_error(&e);
                    }
                    return;
                }
            };
            if automatic && !preferences::read(&owner.state).updates {
                return;
            }
            let dialog = adw::AlertDialog::new(
                Some(&format!(
                    "{} {version}",
                    if cached {
                        tr("Скачана и проверена версия")
                    } else {
                        tr("Доступна версия")
                    }
                )),
                Some(if flatpak && !managed {
                    tr(
                        "Подпись пакета Flatpak проверена. Подтвердите установку в центре приложений и затем перезапустите Звукопись.",
                    )
                } else {
                    tr(
                        "Подпись проверена. После установки Звукопись перезапустится. Если новая версия не откроется, восстановится предыдущая.",
                    )
                }),
            );
            dialog.add_response("cancel", tr("Позже"));
            dialog.set_close_response("cancel");
            dialog.add_response(
                "install",
                if flatpak && !managed {
                    tr("Открыть установщик")
                } else {
                    tr("Установить")
                },
            );
            let target = Rc::downgrade(&owner);
            dialog.connect_response(Some("install"), move |_, _| {
                let Some(c) = target.upgrade() else { return };
                if !c.ready_for_update() {
                    c.show_error(tr(
                        "Сначала закройте редактор и дождитесь окончания обработки.",
                    ));
                    return;
                }
                if flatpak {
                    c.open_flatpak_update(version.clone(), managed);
                    return;
                }
                let Some(app) = c
                    .content
                    .root()
                    .and_downcast::<adw::ApplicationWindow>()
                    .and_then(|w| w.application())
                else {
                    return;
                };
                let version = version.clone();
                let weak = Rc::downgrade(&c);
                glib::spawn_future_local(async move {
                    let staged =
                        gio::spawn_blocking(move || crate::updates::Pending::prepare(&version))
                            .await;
                    let Some(c) = weak.upgrade() else { return };
                    let Ok(Ok(staged)) = staged else {
                        c.show_error(tr("Проверка обновления не прошла."));
                        return;
                    };
                    if !c.ready_for_update() {
                        c.show_error(tr(
                            "Сначала закройте редактор и дождитесь окончания обработки.",
                        ));
                        return;
                    }
                    if staged.confirm().is_ok() {
                        app.quit();
                    } else {
                        c.show_error(tr("Проверка обновления не прошла."));
                    }
                });
            });
            dialog.present(owner.content.root().as_ref());
        };
        self.start_update(input, automatic, done);
    }
    fn refresh(self: &Rc<Self>) {
        self.rebuild_sidebar();
        if self.state.load_error().is_some() {
            self.content.set_visible_child_name("error");
            return;
        }
        let editor_open = self.editor.borrow().is_some();
        let query = self.query.borrow().trim().to_owned();
        let mut cards = visible_cards(
            &self.state.library.borrow(),
            &self.state.storage,
            self.destination.get(),
            &query,
            self.order.get(),
            |id| self.assistant.in_queue(id),
        );
        if let Some(id) = self.state.jobs.active()
            && let Some(card) = cards.iter_mut().find(|c| c.id == id)
        {
            card.status = Some(tr("Обработка…").to_owned());
        }
        self.assistant.decorate(&mut cards);
        self.gallery.replace(cards);
        if self.gallery.is_empty() {
            let heading = if query.is_empty() {
                self.destination_title()
            } else {
                "Найдено: 0".to_owned()
            };
            self.title.set_text(&heading);
            let (icon, title, description) = if !query.is_empty() {
                (
                    "system-search-symbolic",
                    "Ничего не найдено",
                    "Проверьте название или фразу из записи.",
                )
            } else {
                match self.destination.get() {
                    Destination::Queue => (
                        "emblem-ok-symbolic",
                        "Очередь пуста",
                        "Новые задачи появятся здесь.",
                    ),
                    Destination::Favorites => (
                        "non-starred-symbolic",
                        "В избранном пока пусто",
                        "Поставьте звезду на обложке нужной записи.",
                    ),
                    Destination::Project(_) => (
                        "folder-symbolic",
                        "В проекте пока нет записей",
                        "Нажмите «Импорт», чтобы добавить аудио или видео.",
                    ),
                    Destination::Unassigned => (
                        "folder-open-symbolic",
                        "Здесь пока нет записей",
                        "Для импорта без проекта нажмите «Импорт» в этом разделе.",
                    ),
                    _ => (
                        "audio-x-generic-symbolic",
                        "Добавьте первую запись",
                        "Скачайте модель в разделе «Модели», затем нажмите «Импорт».",
                    ),
                }
            };
            self.empty.set_icon_name(Some(icon));
            self.empty.set_title(tr(title));
            self.empty.set_description(Some(tr(description)));
            if !editor_open {
                self.content.set_visible_child_name("empty");
            }
        } else {
            let heading = if query.is_empty() {
                self.destination_title()
            } else {
                format!("Найдено: {}", self.gallery.item_count())
            };
            self.title.set_text(&heading);
            if !editor_open {
                self.content.set_visible_child_name("gallery");
            }
        }
    }
    fn destination_title(&self) -> String {
        match self.destination.get() {
            Destination::All => tr("Все записи").into(),
            Destination::Favorites => tr("Избранное").into(),
            Destination::Queue => tr("Очередь").into(),
            Destination::Unassigned => tr("Без проекта").into(),
            Destination::Project(id) => self
                .state
                .library
                .borrow()
                .projects
                .iter()
                .find(|p| p.id == id)
                .map_or("Записи".into(), |p| p.name.clone()),
        }
    }
    fn show(self: &Rc<Self>, destination: Destination) {
        self.destination.set(destination);
        self.refresh();
    }
    fn open_record(self: &Rc<Self>, id: Uuid) {
        if self.state.saving.get() || self.present_existing(id) {
            self.gallery.selection.unselect_all();
            return;
        }
        let setup = self.state.library.borrow().recordings.iter().any(|r| {
            r.id == id
                && r.capture.is_none()
                && matches!(r.status, Stage::Draft | Stage::Failed | Stage::Cancelled)
        });
        if setup {
            self.gallery.selection.unselect_all();
            self.configure_record(id);
            return;
        }
        if let Some(editor) = self.make_editor(id) {
            self.embed(editor.clone());
            editor.open_requested_minutes();
        }
    }
    fn resume_jobs(self: &Rc<Self>) {
        let library = self.state.library.borrow();
        for record in library
            .recordings
            .iter()
            .filter(|record| record.status == Stage::Queued)
        {
            if let Err(error) = self.state.jobs.enqueue(record) {
                self.show_error(&error);
                break;
            }
        }
    }
    fn process_job_results(self: &Rc<Self>) {
        if self.state.saving.get() {
            return;
        }
        let results = self.state.jobs.drain();
        if results.is_empty() {
            return;
        }
        let controller = self.clone();
        self.state.commit(
            move |library| {
                let mut updated = Vec::new();
                for result in results {
                    let Some(record) = library
                        .recordings
                        .iter_mut()
                        .find(|record| record.id == result.id && record.status == Stage::Queued)
                    else {
                        continue;
                    };
                    updated.push(record.id);
                    match result.result {
                        Ok(processed) => {
                            record.media = Some(processed.media);
                            record.transcript = processed.transcript;
                            record.file_created = processed.file_created;
                            record.status = Stage::Ready;
                            record.failure = result.speaker_error;
                            record.diarize = !record.transcript.names.is_empty();
                        }
                        Err(error) => {
                            record.status = Stage::Failed;
                            record.failure = Some(error);
                        }
                    }
                }
                Ok(updated)
            },
            move |result| {
                let updated = match result {
                    Ok(updated) => updated,
                    Err(error) => {
                        controller.show_error(&format!(
                            "{error} После перезапуска обработка повторится."
                        ));
                        return;
                    }
                };
                if let Some(editor) = controller.editor.borrow().as_ref()
                    && updated.contains(&editor.id)
                {
                    editor.refresh_result();
                    editor.open_requested_minutes();
                }
                for id in &updated {
                    if let Some(editor) = controller.editors.borrow().get(id) {
                        editor.refresh_result();
                        editor.open_requested_minutes();
                    }
                }
                for r in controller
                    .state
                    .library
                    .borrow()
                    .recordings
                    .iter()
                    .filter(|r| updated.contains(&r.id))
                {
                    if r.status == Stage::Ready {
                        preferences::notify(&controller.state, "Расшифровка готова.");
                    }
                    preferences::metric(
                        &controller.state,
                        "transcription",
                        r.status == Stage::Ready,
                        r.media.as_ref().map(|m| m.duration),
                    );
                }
                controller.refresh();
                if let Some(&id) = updated.last() {
                    controller.present_queue_result(id);
                }
            },
        );
    }

    fn present_queue_result(self: &Rc<Self>, id: Uuid) {
        // Finishing a background job must not reveal files, replace an
        // editor, interrupt a dialog or steal focus from another app.
        if self.destination.get() != Destination::Queue
            || !self.query.borrow().trim().is_empty()
            || self.recording.get()
            || self.recovering.get()
            || self.pending_exit.get()
            || self.editor.borrow().is_some()
            || self.has_auxiliary_work()
            || self
                .pages
                .root()
                .and_downcast::<adw::ApplicationWindow>()
                .is_none_or(|main| {
                    !main.is_active() || !main.is_visible() || main.visible_dialog().is_some()
                })
        {
            return;
        }
        let imported = {
            let library = self.state.library.borrow();
            if library
                .recordings
                .iter()
                .any(|r| r.status == Stage::Queued || r.status.is_working())
            {
                return;
            }
            let Some(record) = library.recordings.iter().find(|r| r.id == id) else {
                return;
            };
            if record.status != Stage::Ready || record.media.is_none() {
                return;
            }
            record.capture.is_none()
        };
        self.show(Destination::All);
        self.preview(id);
        if imported && self.preview_open.get() {
            self.source_info(id);
        }
    }
    fn show_error(&self, message: &str) {
        let dialog = adw::AlertDialog::new(
            Some(tr("Звукопись")),
            Some(tr(message
                .strip_prefix("invalid argument: ")
                .unwrap_or(message))),
        );
        dialog.add_response("ok", "OK");
        dialog.present(self.content.root().as_ref());
    }
    fn toggle_favorite(self: &Rc<Self>, id: Uuid) {
        if !self.state.can_save() {
            return;
        }
        let controller = self.clone();
        self.state.commit(
            move |library| {
                let record = library
                    .recordings
                    .iter_mut()
                    .find(|record| record.id == id)
                    .ok_or("Запись больше недоступна.")?;
                record.favorite = Some(record.favorite != Some(true));
                Ok(())
            },
            move |result| match result {
                Ok(()) => controller.refresh(),
                Err(error) => controller.show_error(&error),
            },
        );
    }
    fn rebuild_sidebar(self: &Rc<Self>) {
        while let Some(child) = self.sidebar.first_child() {
            self.sidebar.remove(&child);
        }
        let heading = gtk::Label::new(Some(tr("Медиатека")));
        heading.set_xalign(0.0);
        heading.add_css_class("sidebar-header");
        self.sidebar.append(&heading);
        let library = self.state.library.borrow();
        let records = &library.recordings;
        for (title, icon, destination, count) in [
            (
                "Все записи",
                "audio-x-generic-symbolic",
                Destination::All,
                records.len(),
            ),
            (
                "Избранное",
                "non-starred-symbolic",
                Destination::Favorites,
                records.iter().filter(|r| r.favorite == Some(true)).count(),
            ),
            (
                "Очередь",
                "view-list-symbolic",
                Destination::Queue,
                records
                    .iter()
                    .filter(|r| r.status != Stage::Ready || self.assistant.in_queue(r.id))
                    .count(),
            ),
            (
                "Без проекта",
                "folder-open-symbolic",
                Destination::Unassigned,
                records.iter().filter(|r| r.project_id.is_none()).count(),
            ),
        ] {
            self.sidebar
                .append(&self.nav_row(title, icon, destination, count, -1));
        }
        let projects = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        projects.add_css_class("sidebar-header");
        let label = gtk::Label::new(Some(tr("Проекты")));
        label.set_xalign(0.0);
        label.set_hexpand(true);
        let add = gtk::Button::from_icon_name("list-add-symbolic");
        add.add_css_class("flat");
        add.set_sensitive(self.state.can_save());
        add.set_tooltip_text(Some(tr("Создать проект")));
        let owner = Rc::downgrade(self);
        add.connect_clicked(move |_| {
            if let Some(controller) = owner.upgrade() {
                controller.project_dialog(None)
            }
        });
        projects.append(&label);
        projects.append(&add);
        self.sidebar.append(&projects);
        let counts = project_counts(records);
        for project in &library.projects {
            self.sidebar.append(&self.project_row(
                project,
                counts.get(&project.id).copied().unwrap_or_default(),
            ));
        }
        drop(library);
        let spacer = gtk::Box::new(gtk::Orientation::Vertical, 0);
        spacer.set_vexpand(true);
        self.sidebar.append(&spacer);
        let utilities = gtk::Box::new(gtk::Orientation::Horizontal, 3);
        utilities.set_halign(gtk::Align::End);
        utilities.set_margin_top(14);
        utilities.set_margin_bottom(14);
        utilities.set_margin_end(8);
        let models = labeled_button("Модели", "folder-download-symbolic");
        models.add_css_class("flat");
        models.add_css_class("update-icon");
        models.set_tooltip_text(Some(tr("Модели")));
        models.connect_clicked({
            let state = self.state.clone();
            move |_| crate::models::show(&state)
        });
        utilities.append(&models);
        let options = crate::playback::icon("emblem-system-symbolic", tr("Настройки"));
        options.add_css_class("flat");
        let owner = Rc::downgrade(self);
        options.connect_clicked(move |btn| {
            if let Some(c) = owner.upgrade()
                && let Some(w) = btn.root().and_downcast::<adw::ApplicationWindow>()
            {
                c.settings(&w)
            }
        });
        utilities.append(&options);
        let update = crate::playback::icon("view-refresh-symbolic", tr("Проверить обновления"));
        update.add_css_class("flat");
        let owner = Rc::downgrade(self);
        update.connect_clicked(move |_| {
            if let Some(c) = owner.upgrade() {
                c.update(false);
            }
        });
        utilities.append(&update);
        self.sidebar.append(&utilities);
    }
    fn nav_row(
        self: &Rc<Self>,
        title: &str,
        icon: &str,
        destination: Destination,
        count: usize,
        color: i32,
    ) -> gtk::Button {
        let selected = destination == self.destination.get();
        let row = gtk::Box::new(gtk::Orientation::Horizontal, 9);
        let image = gtk::Image::from_icon_name(icon);
        image.set_pixel_size(16);
        if color >= 0 {
            image.add_css_class(&format!("project-{}", color as usize % 8));
        } else if selected {
            image.add_css_class("selected-icon");
        } else {
            image.add_css_class("dim-label");
        }
        let label = gtk::Label::new(Some(if matches!(destination, Destination::Project(_)) {
            title
        } else {
            tr(title)
        }));
        label.set_xalign(0.0);
        label.set_hexpand(true);
        label.set_ellipsize(gtk::pango::EllipsizeMode::End);
        row.append(&image);
        row.append(&label);
        if count > 0 {
            let count = gtk::Label::new(Some(&count.to_string()));
            count.add_css_class("dim-label");
            row.append(&count);
        }
        let button = gtk::Button::new();
        button.set_child(Some(&row));
        button.add_css_class("sidebar-row");
        if selected {
            button.add_css_class("selected");
        }
        button.set_tooltip_text(Some(title));
        button.connect_clicked({
            let controller = Rc::downgrade(self);
            move |_| {
                if let Some(controller) = controller.upgrade() {
                    controller.show(destination)
                }
            }
        });
        button
    }
}

pub fn present(application: &adw::Application, state: Rc<AppState>) {
    let settings = preferences::read(&state);
    let window = adw::ApplicationWindow::builder()
        .application(application)
        .title(tr("Звукопись"))
        .default_width(1400)
        .default_height(880)
        .build();
    let sidebar = gtk::Box::new(gtk::Orientation::Vertical, 3);
    sidebar.add_css_class("sidebar");
    let title = gtk::Label::new(Some("Все записи"));
    title.set_xalign(0.0);
    title.set_ellipsize(gtk::pango::EllipsizeMode::End);
    title.set_hexpand(true);
    title.add_css_class("library-heading");
    let content = gtk::Stack::new();
    let pages = gtk::Stack::builder()
        .hhomogeneous(false)
        .vhomogeneous(false)
        .build();
    content.set_vexpand(true);
    let open_record = Rc::new(RefCell::new(None::<std::rc::Weak<LibraryController>>));
    let gallery = Gallery::new(&state.resources, {
        let open_record = open_record.clone();
        move |id| {
            if let Some(controller) = open_record
                .borrow()
                .as_ref()
                .and_then(|weak| weak.upgrade())
            {
                let matched = controller
                    .state
                    .library
                    .borrow()
                    .recordings
                    .iter()
                    .find(|r| r.id == id)
                    .is_some_and(|r| {
                        r.media.is_some() && first_match(r, &controller.query.borrow()).is_some()
                    });
                if matched {
                    controller.preview(id)
                } else {
                    controller.open_record(id);
                }
            }
        }
    });
    let empty = adw::StatusPage::new();
    empty.set_vexpand(true);
    content.add_named(&gallery.root, Some("gallery"));
    content.add_named(&empty, Some("empty"));
    let error = adw::StatusPage::builder()
        .icon_name("drive-harddisk-symbolic")
        .title(tr("Не удалось открыть медиатеку"))
        .build();
    if let Some(reason) = state.load_error() {
        let description = format!(
            "{}\n{}",
            tr(reason),
            tr("Файлы медиатеки не изменены. После исправления перезапустите приложение.")
        );
        error.set_description(Some(&description));
        let path = gtk::Label::new(Some(&state.storage.root().to_string_lossy()));
        path.set_wrap(true);
        path.set_wrap_mode(gtk::pango::WrapMode::WordChar);
        path.set_selectable(true);
        error.set_child(Some(&path));
    }
    content.add_named(&error, Some("error"));
    let controller = Rc::new(LibraryController {
        state: state.clone(),
        gallery: gallery.clone(),
        sidebar: sidebar.clone(),
        title: title.clone(),
        content: content.clone(),
        pages: pages.clone(),
        empty: empty.clone(),
        destination: Cell::new(Destination::All),
        order: Cell::new(match settings.sort {
            1 => LibraryOrder::Name,
            2 => LibraryOrder::Duration,
            _ => LibraryOrder::Date,
        }),
        query: RefCell::new(String::new()),
        editor: RefCell::new(None),
        editors: RefCell::default(),
        positions: RefCell::default(),
        preview_open: Cell::new(false),
        busy_files: RefCell::default(),
        assistant: assistant_jobs::AssistantJobs::default(),
        recording: Cell::new(false),
        update_state: transfers::Update::default(),
        tray_process: RefCell::new(None),
        tray_available: Cell::new(false),
        tray_quit: Cell::new(false),
        pending_exit: Cell::new(false),
        recovering: Cell::new(false),
        exit_prompt: Cell::new(false),
        recorder_button: glib::WeakRef::new(),
        recording_controls: RefCell::new(None),
    });
    *open_record.borrow_mut() = Some(Rc::downgrade(&controller));
    gallery.set_menu_handler({
        let weak = Rc::downgrade(&controller);
        move |id, button| {
            if let Some(owner) = weak.upgrade() {
                owner.record_menu(id, button);
            }
        }
    });
    // Favorite clicks need the controller, which is created after the gallery.
    gallery.set_favorite_handler({
        let controller = Rc::downgrade(&controller);
        move |id| {
            if let Some(controller) = controller.upgrade() {
                controller.toggle_favorite(id)
            }
        }
    });

    let head = gtk::Box::new(gtk::Orientation::Horizontal, 14);
    head.set_margin_top(24);
    head.set_margin_bottom(24);
    head.set_margin_start(30);
    head.set_margin_end(30);
    head.append(&title);
    head.append(&sort_menu(&controller));
    let layout = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    layout.add_css_class("linked");
    layout.set_valign(gtk::Align::Center);
    let grid = gtk::ToggleButton::builder()
        .icon_name("view-grid-symbolic")
        .tooltip_text(tr("Сетка"))
        .active(true)
        .build();
    let list = gtk::ToggleButton::builder()
        .icon_name("view-list-symbolic")
        .tooltip_text(tr("Список"))
        .group(&grid)
        .build();
    grid.update_property(&[gtk::accessible::Property::Label(tr("Сетка"))]);
    list.update_property(&[gtk::accessible::Property::Label(tr("Список"))]);
    if !settings.grid {
        list.set_active(true);
        gallery.show_list(true);
    }
    let owner = state.clone();
    list.connect_toggled(move |toggle| {
        gallery.show_list(toggle.is_active());
        preferences::change(&owner, |p| p.grid = !toggle.is_active());
    });
    layout.append(&grid);
    layout.append(&list);
    head.append(&layout);
    let body = gtk::Box::new(gtk::Orientation::Vertical, 0);
    body.append(&head);
    body.append(&content);
    let split = adw::NavigationSplitView::new();
    split.set_min_sidebar_width(210.0);
    split.set_max_sidebar_width(228.0);
    let rail = gtk::ScrolledWindow::builder()
        .child(&sidebar)
        .hscrollbar_policy(gtk::PolicyType::Never)
        .build();
    split.set_sidebar(Some(&adw::NavigationPage::new(&rail, "Медиатека")));
    split.set_content(Some(&adw::NavigationPage::new(&body, "Все записи")));
    if !settings.sidebar {
        split.set_collapsed(true);
        split.set_show_content(true);
    }
    let toolbar = adw::ToolbarView::new();
    toolbar.add_top_bar(&header_bar(&controller, &window, &split));
    toolbar.set_content(Some(&split));
    controller.install_drop_target(&toolbar);
    pages.add_named(&toolbar, Some("library"));
    window.set_content(Some(&pages));
    controller.setup_tray(&window);
    window.connect_close_request({
        let controller = controller.clone();
        move |win| {
            let explicit = controller.tray_quit.replace(false);
            if controller.recording.get() {
                controller.confirm_recording_exit();
                glib::Propagation::Stop
            } else if controller.recovering.get() {
                glib::Propagation::Stop
            } else if controller.tray_available.get() && !explicit {
                win.set_visible(false);
                glib::Propagation::Stop
            } else if controller.state.saving.get()
                || !controller.can_close_library()
                || controller
                    .editor
                    .borrow()
                    .as_ref()
                    .is_some_and(|e| !e.ready_to_leave())
            {
                glib::Propagation::Stop
            } else {
                controller.stop_tray();
                controller.state.jobs.shutdown();
                glib::Propagation::Proceed
            }
        }
    });
    controller.refresh();
    controller.recover_meetings();
    if std::env::var_os("ZVUKOPIS_LIBRARY").is_none() && !cfg!(debug_assertions) {
        if std::env::var_os("ZVUKOPIS_ROLLBACK").is_none()
            && std::env::var_os("ZVUKOPIS_UPDATE_PROBE").is_none()
        {
            controller.update(true);
        }
        let weak = Rc::downgrade(&controller);
        glib::timeout_add_seconds_local(21600, move || {
            if let Some(c) = weak.upgrade() {
                c.update(true);
                glib::ControlFlow::Continue
            } else {
                glib::ControlFlow::Break
            }
        });
    }
    controller.resume_jobs();
    if controller.state.jobs.active().is_some() {
        controller.refresh();
    }
    glib::timeout_add_local(std::time::Duration::from_millis(150), {
        let mut last = controller.state.jobs.active();
        let controller = Rc::downgrade(&controller);
        move || {
            if let Some(controller) = controller.upgrade() {
                let active = controller.state.jobs.active();
                if last != active {
                    last = active;
                    controller.refresh();
                }
                if let Some((id, n)) = controller.state.jobs.progress() {
                    let status = format!("{}  {n}%", tr("Обработка…"));
                    controller.gallery.set_progress(id, &status);
                    if let Some(e) = controller.editor.borrow().as_ref().filter(|e| e.id == id) {
                        e.job_status(&status);
                    }
                    if let Some(e) = controller.editors.borrow().get(&id) {
                        e.job_status(&status);
                    }
                }
                controller.process_job_results();
                glib::ControlFlow::Continue
            } else {
                glib::ControlFlow::Break
            }
        }
    });
    window.present();
    crate::updates::startup(&window, state.can_save());
    if std::env::var_os("ZVUKOPIS_ROLLBACK").is_some() {
        controller.show_error(tr(
            "Обновление не удалось. Запущена предыдущая версия. Медиатека сохранена.",
        ));
    }
}

fn header_bar(
    controller: &Rc<LibraryController>,
    window: &adw::ApplicationWindow,
    split: &adw::NavigationSplitView,
) -> adw::HeaderBar {
    let header = adw::HeaderBar::new();
    header.add_css_class("titlebar");
    let brand = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    let toggle = gtk::Button::from_icon_name("view-dual-symbolic");
    toggle.add_css_class("flat");
    toggle.set_tooltip_text(Some(tr("Боковое меню")));
    toggle.connect_clicked({
        let split = split.clone();
        let state = controller.state.clone();
        move |_| {
            if split.is_collapsed() {
                split.set_collapsed(false);
            } else {
                split.set_collapsed(true);
                split.set_show_content(true);
            }
            preferences::change(&state, |p| p.sidebar = !split.is_collapsed());
        }
    });
    brand.append(&toggle);
    let icon_path = controller.state.resources.join("AppIcon.png");
    if icon_path.is_file() {
        let icon = gtk::Image::from_file(icon_path);
        icon.set_pixel_size(30);
        brand.append(&icon);
    }
    let label = gtk::Label::new(Some(tr("Звукопись")));
    label.add_css_class("brand");
    brand.append(&label);
    header.pack_start(&brand);
    let search = gtk::SearchEntry::new();
    search.set_placeholder_text(Some(tr("Найти запись или фразу")));
    search.set_hexpand(true);
    search.set_size_request(180, -1);
    search.add_css_class("header-search");
    search.connect_search_changed({
        let controller = controller.clone();
        move |entry| {
            *controller.query.borrow_mut() = entry.text().to_string();
            controller.refresh();
        }
    });
    let search_width = adw::Clamp::builder()
        .maximum_size(360)
        .tightening_threshold(230)
        .child(&search)
        .build();
    header.set_title_widget(Some(&search_width));
    let import = labeled_button("Импорт", "document-open-symbolic");
    import.add_css_class("action-button");
    import.set_sensitive(controller.state.can_save());
    import.connect_clicked({
        let controller = controller.clone();
        let window = window.downgrade();
        move |_| {
            if let Some(w) = window.upgrade() {
                controller.choose_files(&w)
            }
        }
    });
    header.pack_end(&import);
    let record = labeled_button("Записать", "media-record-symbolic");
    controller.recorder_button.set(Some(&record));
    record.add_css_class("suggested-action");
    record.set_sensitive(controller.state.can_save());
    let owner = Rc::downgrade(controller);
    record.connect_clicked(move |button| {
        if let Some(c) = owner.upgrade() {
            c.start_recording(button)
        }
    });
    header.pack_end(&record);
    let weak = Rc::downgrade(controller);
    let keyboard = gtk::EventControllerKey::new();
    keyboard.set_propagation_phase(gtk::PropagationPhase::Capture);
    keyboard.connect_key_pressed(move |_, key, _, mods| {
        use gtk::gdk::{Key, ModifierType as M};
        let Some(c) = weak.upgrade() else {
            return glib::Propagation::Proceed;
        };
        let Some(main) = c.pages.root().and_downcast::<adw::ApplicationWindow>() else {
            return glib::Propagation::Proceed;
        };
        if c.editor.borrow().is_some()
            || main.visible_dialog().is_some()
            || !mods.contains(M::CONTROL_MASK)
            || mods.intersects(M::ALT_MASK | M::SUPER_MASK)
        {
            return glib::Propagation::Proceed;
        }
        match (key.to_lower(), mods.contains(M::SHIFT_MASK)) {
            (Key::o, false) if import.is_sensitive() => import.emit_clicked(),
            (Key::r, true) if record.is_sensitive() => record.emit_clicked(),
            (Key::n, false) if c.state.can_save() => c.project_dialog(None),
            (Key::k | Key::f, false) => {
                search.grab_focus();
                search.select_region(0, -1);
            }
            (Key::s, true) => toggle.emit_clicked(),
            (Key::_1, false) => c.show(Destination::All),
            (Key::_2, false) => crate::models::show(&c.state),
            (Key::comma, false) => c.settings(&main),
            _ => return glib::Propagation::Proceed,
        }
        glib::Propagation::Stop
    });
    window.add_controller(keyboard);
    header
}

fn labeled_button(text: &str, icon: &str) -> gtk::Button {
    let content = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    content.append(&gtk::Image::from_icon_name(icon));
    let label = gtk::Label::new(Some(tr(text)));
    label.add_css_class("translated");
    content.append(&label);
    let button = gtk::Button::new();
    button.set_child(Some(&content));
    button
}

fn sort_menu(controller: &Rc<LibraryController>) -> gtk::MenuButton {
    let popover = gtk::Popover::new();
    let caption = gtk::Label::new(Some(tr("По дате")));
    caption.add_css_class("translated");
    let choices = gtk::Box::new(gtk::Orientation::Vertical, 2);
    choices.add_css_class("menu-content");
    let mut previous: Option<gtk::CheckButton> = None;
    for (order, text) in [
        (LibraryOrder::Date, "По дате"),
        (LibraryOrder::Name, "По названию"),
        (LibraryOrder::Duration, "По длительности"),
    ] {
        let button = gtk::CheckButton::with_label(tr(text));
        if order == controller.order.get() {
            caption.set_label(tr(text));
            button.set_active(true);
        }
        if let Some(previous) = &previous {
            button.set_group(Some(previous));
        }
        button.connect_toggled({
            let controller = Rc::downgrade(controller);
            let popover = popover.downgrade();
            let caption = caption.clone();
            move |button| {
                if button.is_active()
                    && let Some(controller) = controller.upgrade()
                    && let Some(popover) = popover.upgrade()
                {
                    controller.order.set(order);
                    preferences::change(&controller.state, |p| p.sort = order as u8);
                    caption.set_text(tr(text));
                    popover.popdown();
                    controller.refresh();
                }
            }
        });
        choices.append(&button);
        previous = Some(button);
    }
    popover.set_child(Some(&choices));
    let label = gtk::Box::new(gtk::Orientation::Horizontal, 7);
    label.append(&gtk::Image::from_icon_name("view-sort-ascending-symbolic"));
    label.append(&caption);
    let menu = gtk::MenuButton::new();
    menu.set_valign(gtk::Align::Center);
    menu.set_child(Some(&label));
    menu.set_popover(Some(&popover));
    menu.add_css_class("flat");
    menu.set_tooltip_text(Some(tr("Сортировка")));
    menu
}

fn project_counts(records: &[Recording]) -> HashMap<Uuid, usize> {
    let mut counts = HashMap::new();
    for id in records.iter().filter_map(|r| r.project_id) {
        *counts.entry(id).or_default() += 1;
    }
    counts
}

fn visible_cards(
    library: &zvuk_core::Library,
    storage: &zvuk_core::Storage,
    destination: Destination,
    query: &str,
    order: LibraryOrder,
    in_queue: impl Fn(Uuid) -> bool,
) -> Vec<CardData> {
    let mut records: Vec<_> = library
        .recordings
        .iter()
        .filter(|r| {
            matches(r, destination, query)
                || (destination == Destination::Queue
                    && in_queue(r.id)
                    && matches(r, Destination::All, query))
        })
        .collect();
    match order {
        LibraryOrder::Name => records.sort_by_cached_key(|r| r.title.to_lowercase()),
        LibraryOrder::Date => records.sort_by(|a, b| {
            b.file_created
                .unwrap_or(b.created)
                .total_cmp(&a.file_created.unwrap_or(a.created))
        }),
        LibraryOrder::Duration => records.sort_by(|a, b| {
            b.media
                .as_ref()
                .map_or(0.0, |m| m.duration)
                .total_cmp(&a.media.as_ref().map_or(0.0, |m| m.duration))
        }),
    }
    let projects: HashMap<_, _> = library.projects.iter().map(|p| (p.id, p)).collect();
    let calendar = Calendar::now();
    records
        .into_iter()
        .map(|record| {
            let project = record.project_id.and_then(|id| projects.get(&id).copied());
            let mut card = CardData::new(record, project, storage, &calendar);
            if let Some((_, p)) = first_match(record, query) {
                card.hit = Some(format!(
                    "{}  ·  {}",
                    zvuk_core::export::clock(p.start, false),
                    summary_match(&p.text, query)
                ));
            }
            card
        })
        .collect()
}

fn summary_match(text: &str, query: &str) -> String {
    let lowered = text.to_lowercase();
    let index = lowered
        .find(&query.trim().to_lowercase())
        .map_or(0, |i| lowered[..i].chars().count());
    let snippet = text
        .chars()
        .skip(index.saturating_sub(9))
        .take(180)
        .collect::<String>()
        .replace('\n', " ");
    if index > 9 {
        format!("…{snippet}")
    } else {
        snippet
    }
}

fn first_match<'a>(r: &'a Recording, query: &str) -> Option<(usize, &'a zvuk_core::Phrase)> {
    let query = query.trim();
    if query.is_empty() {
        return None;
    }
    let query = query.to_lowercase();
    r.transcript
        .phrases
        .iter()
        .enumerate()
        .find(|(_, p)| p.text.to_lowercase().contains(&query))
}
fn matches(record: &Recording, destination: Destination, query: &str) -> bool {
    let in_section = match destination {
        Destination::All => true,
        Destination::Favorites => record.favorite == Some(true),
        Destination::Queue => record.status != Stage::Ready,
        Destination::Unassigned => record.project_id.is_none(),
        Destination::Project(id) => record.project_id == Some(id),
    };
    in_section && (query.is_empty() || record.matches(query))
}

fn create_project(library: &mut zvuk_core::Library, name: String) -> Result<Uuid, String> {
    if name.trim().is_empty()
        || library
            .projects
            .iter()
            .any(|p| p.name.to_lowercase() == name.to_lowercase())
    {
        return Err("Укажите уникальное название проекта.".into());
    }
    let id = Uuid::new_v4();
    library.projects.push(zvuk_core::Project {
        id,
        name,
        color: (library.projects.len() % 8) as i32,
        extra: Default::default(),
    });
    Ok(id)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    #[test]
    fn project_filter_isolated_and_name_unique() {
        let mut lib = zvuk_core::Library::default();
        let id = create_project(&mut lib, "Планёрки".into()).unwrap();
        assert!(create_project(&mut lib, "планёрки".into()).is_err());
        assert_eq!(lib.projects.len(), 1);
        let mut record = Recording::new("демо.mp3".into());
        record.project_id = Some(id);
        assert!(matches(&record, Destination::Project(id), "ДЕМО"));
        assert!(!matches(&record, Destination::Unassigned, ""));
        assert!(!matches(&record, Destination::Project(Uuid::new_v4()), ""));
    }
    #[test]
    fn ten_thousand_recordings_round_trip_and_gallery() {
        let dir = tempfile::tempdir().unwrap();
        let store = zvuk_core::Storage::new(dir.path());
        let mut library = zvuk_core::Library::default();
        for i in 0..100 {
            create_project(&mut library, format!("Группа {i}")).unwrap();
        }
        let mut ids = Vec::new();
        for i in 0..10_000 {
            let mut record = Recording::new(dir.path().join(format!("Встреча {i:05}.mp4")));
            record.status = Stage::Ready;
            record.created = 1_750_000_000. + f64::from(i);
            record.project_id = Some(library.projects[i as usize % 100].id);
            record.favorite = Some(i % 25 == 0);
            record.transcript.phrases.push(zvuk_core::Phrase::new(
                0.,
                1.,
                0,
                format!("Тема {i:05}"),
            ));
            ids.push(record.id);
            library.recordings.push(record);
        }
        let start = std::time::Instant::now();
        store.save(&library).unwrap();
        drop(library);
        let mut loaded = store.load().unwrap();
        let counts = project_counts(&loaded.recordings);
        assert_eq!(counts.len(), 100);
        assert!(counts.values().all(|n| *n == 100));
        let render = std::time::Instant::now();
        let cards = visible_cards(
            &loaded,
            &store,
            Destination::All,
            "",
            LibraryOrder::Date,
            |_| false,
        );
        assert_eq!(cards.len(), 10_000);
        assert_eq!(cards[0].id, ids[9999]);
        assert_eq!(cards[0].project, "Группа 99");
        let gallery_time = render.elapsed();
        let favorites = visible_cards(
            &loaded,
            &store,
            Destination::Favorites,
            "",
            LibraryOrder::Name,
            |_| false,
        );
        assert_eq!(favorites.len(), 400);
        assert_eq!(favorites[0].id, ids[0]);
        let found = visible_cards(
            &loaded,
            &store,
            Destination::All,
            "ТЕМА 09999",
            LibraryOrder::Name,
            |_| false,
        );
        assert_eq!(found.len(), 1);
        assert_eq!(found[0].id, ids[9999]);
        loaded.recordings[9999].favorite = Some(true);
        store.save(&loaded).unwrap();
        let reread = zvuk_core::Storage::new(dir.path()).load().unwrap();
        assert!(reread.recordings.iter().map(|r| r.id).eq(ids));
        assert_eq!(reread.recordings[9999].favorite, Some(true));
        eprintln!(
            "10,000 recordings, 100 projects, cards {:?}, save + reload + queries + resave + reopen {:?}",
            gallery_time,
            start.elapsed()
        );
    }
    #[test]
    fn publish_only_a_successful_background_commit() {
        let dir = tempfile::tempdir().unwrap();
        let state = Rc::new(AppState {
            storage: zvuk_core::Storage::new(dir.path()),
            library: RefCell::default(),
            resources: dir.path().into(),
            jobs: crate::jobs::JobQueue::with_storage(&zvuk_core::Storage::new(dir.path())),
            load_error: None,
            saving: Cell::new(false),
        });
        let context = glib::MainContext::new();
        context
            .with_thread_default(|| {
                state.commit(
                    |next| {
                        next.recordings
                            .push(Recording::new(PathBuf::from("demo.mp4")));
                        Ok(())
                    },
                    |result| result.unwrap(),
                );
                assert!(state.library.borrow().recordings.is_empty());
                while state.saving.get() {
                    context.iteration(true);
                }
                assert_eq!(state.library.borrow().recordings.len(), 1);
                let other = zvuk_core::Storage::new(dir.path());
                let mut external = other.load().unwrap();
                external.initialized = true;
                other.save(&external).unwrap();
                state.commit(
                    |next| {
                        next.recordings.clear();
                        Ok(())
                    },
                    |result| assert!(result.is_err()),
                );
                while state.saving.get() {
                    context.iteration(true);
                }
                assert_eq!(state.library.borrow().recordings.len(), 1);
            })
            .unwrap();
        assert_eq!(state.storage.load().unwrap().recordings.len(), 1);
    }
    #[test]
    fn filters_match_the_native_library() {
        let mut record = Recording::new(PathBuf::from("meeting.mp3"));
        assert!(matches(&record, Destination::All, ""));
        assert!(matches(&record, Destination::Queue, ""));
        assert!(matches(&record, Destination::Unassigned, ""));
        assert!(!matches(&record, Destination::Favorites, ""));
        record.status = Stage::Ready;
        assert!(!matches(&record, Destination::Queue, ""));
        record.favorite = Some(true);
        assert!(matches(&record, Destination::Favorites, ""));
        assert!(matches(&record, Destination::All, "MEETING"));
        assert!(!matches(&record, Destination::All, "other"));
    }
}
