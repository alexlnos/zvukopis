use super::*;
use gtk::gdk;
use std::path::{Path, PathBuf};
use zvuk_core::{Library, Storage};

const MODELS: [SpeechModel; 4] = [
    SpeechModel::GigaAm4,
    SpeechModel::GigaAm3,
    SpeechModel::WhisperSmall,
    SpeechModel::WhisperTurbo,
];
const LANGUAGES: [(&str, &str); 15] = [
    ("", "Автоопределение языка"),
    ("ru", "Русский"),
    ("en", "Английский"),
    ("fr", "Французский"),
    ("de", "Немецкий"),
    ("es", "Испанский"),
    ("it", "Итальянский"),
    ("pt", "Португальский"),
    ("uk", "Украинский"),
    ("pl", "Польский"),
    ("zh", "Китайский"),
    ("ja", "Японский"),
    ("ko", "Корейский"),
    ("tr", "Турецкий"),
    ("ar", "Арабский"),
];

fn supported(p: &Path) -> bool {
    p.is_absolute()
        && p.is_file()
        && p.extension().and_then(|v| v.to_str()).is_some_and(|ext| {
            zvuk_core::media::EXTENSIONS
                .iter()
                .any(|v| ext.eq_ignore_ascii_case(v))
        })
}

fn picker() -> gtk::FileDialog {
    let dialog = gtk::FileDialog::new();
    dialog.set_title(tr("Импорт записей"));
    let filter = gtk::FileFilter::new();
    filter.set_name(Some(tr("Аудио и видео")));
    for ext in zvuk_core::media::EXTENSIONS {
        filter.add_suffix(ext);
    }
    let filters = gio::ListStore::new::<gtk::FileFilter>();
    filters.append(&filter);
    dialog.set_filters(Some(&filters));
    dialog.set_default_filter(Some(&filter));
    dialog
}

fn language(model: SpeechModel, choice: usize) -> String {
    match model {
        SpeechModel::GigaAm4 => "",
        SpeechModel::GigaAm3 => "ru",
        _ => LANGUAGES.get(choice).map_or("", |l| l.0),
    }
    .into()
}

fn replaceable(record: &Recording) -> bool {
    record.capture.is_none()
        && record.media.is_none()
        && record.transcript.phrases.is_empty()
        && matches!(
            record.status,
            Stage::Draft | Stage::Failed | Stage::Cancelled
        )
}

struct Options {
    project: Option<Uuid>,
    model: SpeechModel,
    language: String,
    voices: bool,
    count: Option<i32>,
    minutes: bool,
    start: bool,
    replacement: Option<PathBuf>,
}

fn prepare(
    lib: &mut Library,
    storage: &Storage,
    incoming: Vec<PathBuf>,
    existing: Option<Uuid>,
    opts: Options,
) -> Result<Vec<Uuid>, String> {
    if opts
        .project
        .is_some_and(|id| !lib.projects.iter().any(|p| p.id == id))
    {
        return Err("Проект больше недоступен.".into());
    }
    if opts.start {
        crate::jobs::model_path(opts.model, storage)?;
        if opts.voices && !zvuk_core::speakers::verified(storage) {
            return Err("Сначала установите «Разделение по спикерам» в разделе «Модели».".into());
        }
    }
    let mut batch = if let Some(id) = existing {
        let mut r = lib
            .recordings
            .iter()
            .find(|r| r.id == id)
            .cloned()
            .ok_or("Запись больше недоступна.")?;
        if r.capture.is_some() {
            if !(opts.start
                && matches!(r.status, Stage::Ready | Stage::Cancelled | Stage::Failed)
                && r.transcript.phrases.is_empty())
            {
                return Err("Запись уже обработана.".into());
            }
            r.source = storage
                .copy(&r)
                .filter(|p| p.is_file())
                .ok_or("Файл записи недоступен.")?;
        } else if !matches!(r.status, Stage::Draft | Stage::Cancelled | Stage::Failed) {
            return Err("Запись уже обработана.".into());
        }
        if let Some(replacement) = opts.replacement {
            if !replaceable(&r) || !supported(&replacement) {
                return Err("Файл записи недоступен.".into());
            }
            let new = Recording::new(replacement);
            if r.source.file_stem().and_then(|s| s.to_str()) == Some(&r.title) {
                r.title = new.title;
            }
            r.source = new.source;
            r.file_created = None;
        }
        vec![r]
    } else {
        if incoming.is_empty() || !incoming.iter().all(|path| supported(path)) {
            return Err("Выберите доступные аудио- или видеофайлы.".into());
        }
        incoming.into_iter().map(Recording::new).collect()
    };
    for r in &mut batch {
        if opts.start && !supported(&r.source) {
            return Err("Файл записи недоступен.".into());
        }
        if r.capture.is_none() && r.file_created.is_none() {
            r.file_created = std::fs::metadata(&r.source)
                .and_then(|m| m.created())
                .ok()
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .map(|s| s.as_secs_f64());
        }
        r.project_id = opts.project;
        r.model = opts.model;
        r.language = opts.language.clone();
        r.diarize = opts.voices;
        r.speaker_count = opts.count.filter(|_| opts.voices);
        r.wants_minutes = opts.minutes;
        r.failure = None;
        r.status = if opts.start {
            Stage::Queued
        } else {
            Stage::Draft
        };
    }
    let ids = batch.iter().map(|r| r.id).collect();
    if let Some(id) = existing {
        let old = lib
            .recordings
            .iter_mut()
            .find(|r| r.id == id)
            .ok_or("Запись больше недоступна.")?;
        *old = batch.remove(0);
    } else {
        lib.recordings.splice(0..0, batch);
    }
    lib.initialized = true;
    Ok(ids)
}

fn file_caption(path: &Path) -> String {
    let name = path.file_name().unwrap_or_default().to_string_lossy();
    let date = std::fs::metadata(path)
        .and_then(|m| m.created())
        .ok()
        .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
        .and_then(|d| glib::DateTime::from_unix_local(d.as_secs() as i64).ok())
        .and_then(|d| {
            d.format(if preferences::english() {
                "%Y-%m-%d %H:%M"
            } else {
                "%d.%m.%Y %H:%M"
            })
            .ok()
        });
    date.map_or_else(|| name.to_string(), |when| format!("{name}  ·  {when}"))
}
fn row(label: &str, field: &impl IsA<gtk::Widget>) -> gtk::Box {
    let row = gtk::Box::new(gtk::Orientation::Horizontal, 12);
    let label = gtk::Label::new(Some(tr(label)));
    label.set_xalign(0.);
    label.set_hexpand(true);
    row.append(&label);
    row.append(field);
    row
}
impl LibraryController {
    pub(super) fn choose_files(self: &Rc<Self>, window: &adw::ApplicationWindow) {
        if !self.state.can_save() {
            return;
        }
        let weak = Rc::downgrade(self);
        picker().open_multiple(Some(window), None::<&gio::Cancellable>, move |reply| {
            let (Ok(files), Some(c)) = (reply, weak.upgrade()) else {
                return;
            };
            let items = (0..files.n_items())
                .filter_map(|i| files.item(i).and_downcast::<gio::File>())
                .collect::<Vec<_>>();
            c.receive_files(items);
        });
    }

    pub(super) fn install_drop_target(self: &Rc<Self>, target: &adw::ToolbarView) {
        let drop = gtk::DropTarget::new(gdk::FileList::static_type(), gdk::DragAction::COPY);
        let weak = Rc::downgrade(self);
        drop.connect_drop(move |target, value, _, _| {
            if let Some(w) = target.widget() {
                w.remove_css_class("receiving-files");
            }
            let (Ok(list), Some(owner)) = (value.get::<gdk::FileList>(), weak.upgrade()) else {
                return false;
            };
            owner.receive_files(list.files())
        });
        drop.connect_enter(|target, _, _| {
            if let Some(w) = target.widget() {
                w.add_css_class("receiving-files");
            }
            gdk::DragAction::COPY
        });
        drop.connect_leave(|target| {
            if let Some(w) = target.widget() {
                w.remove_css_class("receiving-files");
            }
        });
        target.add_controller(drop);
    }

    fn receive_files(self: &Rc<Self>, files: Vec<gio::File>) -> bool {
        if !self.state.can_save() || files.is_empty() {
            return false;
        }
        let paths = files
            .iter()
            .filter_map(|f| f.path())
            .filter(|p| supported(p))
            .collect::<Vec<_>>();
        if paths.len() != files.len() {
            self.show_error(tr("Выберите доступные аудио- или видеофайлы."));
            return false;
        }
        self.import_dialog(paths, None, &self.content);
        true
    }

    pub(super) fn configure_record(self: &Rc<Self>, id: Uuid) {
        self.configure_in(id, &self.content);
    }

    pub(crate) fn configure_in(self: &Rc<Self>, id: Uuid, host: &impl IsA<gtk::Widget>) {
        let record = self
            .state
            .library
            .borrow()
            .recordings
            .iter()
            .find(|r| r.id == id)
            .cloned();
        if let Some(r) = record {
            self.import_dialog(vec![r.source.clone()], Some(r), host);
        }
    }

    fn import_dialog(
        self: &Rc<Self>,
        files: Vec<PathBuf>,
        old: Option<Recording>,
        host: &impl IsA<gtk::Widget>,
    ) {
        let lib = self.state.library.borrow();
        let existing = old.as_ref().map(|r| r.id);
        let captured = old.as_ref().is_some_and(|r| r.capture.is_some());
        let prompt = adw::AlertDialog::new(
            Some(tr(if existing.is_some() {
                "Параметры записи"
            } else {
                "Импорт записей"
            })),
            None,
        );
        let fields = gtk::Box::new(gtk::Orientation::Vertical, 10);
        let names = files
            .iter()
            .map(|p| file_caption(p))
            .collect::<Vec<_>>()
            .join("\n");
        let title = gtk::Label::new(Some(&names));
        title.set_xalign(0.);
        title.set_max_width_chars(44);
        title.set_ellipsize(gtk::pango::EllipsizeMode::Middle);
        title.set_tooltip_text(files.first().and_then(|p| p.to_str()));
        title.add_css_class("heading");
        fields.append(
            &gtk::ScrolledWindow::builder()
                .propagate_natural_height(true)
                .max_content_height(74)
                .hscrollbar_policy(gtk::PolicyType::Never)
                .child(&title)
                .build(),
        );
        if let Some(error) = old.as_ref().and_then(|r| r.failure.as_deref()) {
            let label = gtk::Label::new(Some(tr(error)));
            label.add_css_class("error");
            label.set_wrap(true);
            label.set_max_width_chars(48);
            label.set_lines(3);
            label.set_ellipsize(gtk::pango::EllipsizeMode::End);
            fields.append(&label);
        }
        let replacement = Rc::new(RefCell::new(None));
        if old.as_ref().is_some_and(replaceable) {
            let group = gtk::Box::new(gtk::Orientation::Horizontal, 8);
            let browse = gtk::Button::with_label(tr("Выбрать файл…"));
            let back = gtk::Button::with_label(tr("Вернуть прежний"));
            back.set_visible(false);
            group.append(&browse);
            group.append(&back);
            fields.append(&group);
            let path = replacement.clone();
            let label = title.clone();
            let reset = back.clone();
            browse.connect_clicked(move |b| {
                let parent = b.root().and_downcast::<gtk::Window>();
                let path = path.clone();
                let title = label.clone();
                let reset = reset.clone();
                picker().open(parent.as_ref(), None::<&gio::Cancellable>, move |reply| {
                    if let Ok(file) = reply
                        && let Some(p) = file.path()
                    {
                        title.set_text(&file_caption(&p));
                        title.set_tooltip_text(p.to_str());
                        reset.set_visible(true);
                        path.replace(Some(p));
                    }
                });
            });
            let path = replacement.clone();
            let original = files[0].clone();
            back.connect_clicked(move |b| {
                path.take();
                title.set_text(&names);
                title.set_tooltip_text(original.to_str());
                b.set_visible(false);
            });
        }
        let projects = gtk::StringList::new(&[tr("Без проекта")]);
        let mut ids = vec![None];
        for p in &lib.projects {
            projects.append(&p.name);
            ids.push(Some(p.id));
        }
        let selected = old.as_ref().map_or_else(
            || match self.destination.get() {
                Destination::Project(id) => Some(id),
                _ => None,
            },
            |r| r.project_id,
        );
        let project = gtk::DropDown::new(Some(projects), None::<gtk::Expression>);
        project.set_selected(ids.iter().position(|&p| p == selected).unwrap_or(0) as u32);
        fields.append(&row("Проект", &project));
        let labels = MODELS.map(|m| m.title());
        let model = gtk::DropDown::from_strings(&labels);
        let speech = old
            .as_ref()
            .map(|r| r.model)
            .or(lib.selected_model)
            .filter(|m| m.is_speech())
            .or_else(|| {
                MODELS
                    .into_iter()
                    .find(|m| crate::jobs::model_path(*m, &self.state.storage).is_ok())
            })
            .unwrap_or(SpeechModel::GigaAm4);
        let selection = MODELS.iter().position(|m| *m == speech).unwrap_or_default();
        model.set_selected(selection as u32);
        let model_row = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        model_row.append(&model);
        let catalog = crate::playback::icon("folder-download-symbolic", "Модели");
        let state = self.state.clone();
        catalog.connect_clicked(move |_| crate::models::show(&state));
        model_row.append(&catalog);
        fields.append(&row("Модель речи", &model_row));
        let lang = gtk::DropDown::from_strings(&LANGUAGES.map(|l| tr(l.1)));
        let value = old.as_ref().map_or("ru", |r| r.language.as_str());
        lang.set_selected(
            LANGUAGES
                .iter()
                .position(|l| l.0 == value)
                .unwrap_or_default() as u32,
        );
        let language_row = row("Язык записи", &lang);
        fields.append(&language_row);
        let available = gtk::Label::new(None);
        available.set_wrap(true);
        available.set_max_width_chars(48);
        available.set_xalign(0.);
        available.add_css_class("secondary");
        fields.append(&available);
        let state = self.state.clone();
        let action = prompt.downgrade();
        let refresh = move |m: &gtk::DropDown| {
            let Some(prompt) = action.upgrade() else {
                return;
            };
            let model = MODELS[m.selected() as usize];
            language_row.set_visible(!model.is_gigaam());
            let installed = crate::jobs::model_path(model, &state.storage).is_ok();
            prompt.set_response_enabled("start", installed);
            available.set_text(tr(if captured {
                "Установите модель в разделе «Модели»."
            } else {
                "Установите модель в разделе «Модели». Параметры можно сохранить в черновиках."
            }));
            available.set_visible(!installed);
        };
        let voices = gtk::CheckButton::with_label(tr("Разделить по спикерам"));
        let speaker_ready = zvuk_core::speakers::verified(&self.state.storage);
        voices.set_sensitive(speaker_ready);
        let hint = tr("В разделе «Модели» скачайте «Разделение по спикерам».");
        voices.set_tooltip_text((!speaker_ready).then_some(hint));
        voices.set_active(
            speaker_ready
                && old
                    .as_ref()
                    .map_or_else(|| preferences::read(&self.state).speakers, |r| r.diarize),
        );
        // Keep a pre-existing larger limit when opening an older project.
        let limit = old
            .as_ref()
            .and_then(|r| r.speaker_count)
            .unwrap_or(12)
            .clamp(12, 32);
        let count = gtk::SpinButton::with_range(0., limit as f64, 1.);
        count.set_value(
            old.as_ref()
                .and_then(|r| r.speaker_count)
                .unwrap_or_default() as f64,
        );
        let count_row = row("Максимум участников · 0 — автоматически", &count);
        count_row.set_visible(voices.is_active());
        fields.append(&voices);
        fields.append(&count_row);
        voices.connect_toggled(move |b| count_row.set_visible(b.is_active()));
        let minutes = gtk::CheckButton::with_label(tr("Облачный протокол"));
        minutes.set_active(old.as_ref().is_some_and(|r| r.wants_minutes));
        fields.append(&minutes);
        let notice = gtk::Label::new(Some(tr(
            "Перед отправкой можно проверить текст и выбрать сервис.",
        )));
        notice.set_xalign(0.);
        notice.set_max_width_chars(48);
        notice.set_wrap(true);
        notice.set_visible(minutes.is_active());
        notice.add_css_class("secondary");
        fields.append(&notice);
        minutes.connect_toggled(move |b| notice.set_visible(b.is_active()));
        prompt.set_extra_child(Some(&fields));
        prompt.add_response("cancel", tr("Отмена"));
        prompt.set_close_response("cancel");
        if !captured {
            prompt.add_response("draft", tr("В черновики"));
        }
        prompt.add_response(
            "start",
            tr(if old.as_ref().is_some_and(|r| r.status == Stage::Failed) {
                "Повторить"
            } else {
                "Расшифровать"
            }),
        );
        prompt.set_response_appearance("start", adw::ResponseAppearance::Suggested);
        prompt.set_default_response(Some("start"));
        let refresh = Rc::new(refresh);
        refresh(&model);
        let tick = model.downgrade();
        let voice_toggle = voices.downgrade();
        let store = self.state.storage.clone();
        let mut revision = crate::models::revision();
        let f = refresh.clone();
        glib::timeout_add_local(std::time::Duration::from_millis(900), move || {
            let Some(m) = tick.upgrade() else {
                return glib::ControlFlow::Break;
            };
            if revision != crate::models::revision()
                && let Some(button) = voice_toggle.upgrade()
            {
                revision = crate::models::revision();
                let ready = zvuk_core::speakers::verified(&store);
                if button.is_sensitive() != ready {
                    button.set_sensitive(ready);
                    button.set_tooltip_text((!ready).then_some(hint));
                    button.set_active(ready);
                }
            }
            f(&m);
            glib::ControlFlow::Continue
        });
        model.connect_selected_notify(move |m| refresh(m));
        let weak = Rc::downgrade(self);
        prompt.connect_response(None, move |_, response| {
            if !matches!(response, "start" | "draft") {
                return;
            }
            let Some(c) = weak.upgrade() else { return };
            let model = MODELS[model.selected() as usize];
            let start = response == "start";
            let opts = Options {
                start,
                project: ids.get(project.selected() as usize).copied().flatten(),
                model,
                language: language(model, lang.selected() as usize),
                voices: voices.is_active(),
                count: (count.value_as_int() > 0).then(|| count.value_as_int()),
                minutes: minutes.is_active(),
                replacement: replacement.take(),
            };
            let store = c.state.storage.clone();
            let files = files.clone();
            let state = c.state.clone();
            state.commit(
                move |lib| prepare(lib, &store, files, existing, opts),
                move |result| {
                    let ids = match result {
                        Ok(ids) => ids,
                        Err(e) => {
                            c.show_error(tr(&e));
                            return;
                        }
                    };
                    if start {
                        for r in c
                            .state
                            .library
                            .borrow()
                            .recordings
                            .iter()
                            .filter(|r| ids.contains(&r.id))
                        {
                            if let Err(e) = c.state.jobs.enqueue(r) {
                                c.show_error(tr(&e));
                            }
                        }
                    }
                    if let Some(id) = existing {
                        c.refresh_import(id);
                    }
                    if !start && c.editor.borrow().is_none() {
                        c.destination.set(Destination::Queue);
                    }
                    c.refresh();
                },
            );
        });
        prompt.present(host.root().as_ref());
    }

    fn refresh_import(&self, id: Uuid) {
        if let Some(e) = self.editor.borrow().as_ref().filter(|e| e.id == id) {
            e.refresh_result();
        }
        if let Some(e) = self.editors.borrow().get(&id) {
            e.refresh_result();
        }
    }

    pub(super) fn cancel_import(self: &Rc<Self>, id: Uuid) {
        let owner = self.clone();
        self.state.commit(
            move |lib| {
                let r = lib
                    .recordings
                    .iter_mut()
                    .find(|r| r.id == id && (r.status == Stage::Queued || r.status.is_working()))
                    .ok_or("Запись уже обработана.")?;
                r.status = Stage::Cancelled;
                r.failure = None;
                Ok(())
            },
            move |res| match res {
                Ok(()) => {
                    owner.state.jobs.cancel(id);
                    owner.refresh_import(id);
                    owner.refresh();
                }
                Err(e) => owner.show_error(tr(&e)),
            },
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn options() -> Options {
        Options {
            project: None,
            model: SpeechModel::WhisperSmall,
            language: "pl".into(),
            voices: true,
            count: Some(4),
            minutes: true,
            start: false,
            replacement: None,
        }
    }

    #[test]
    fn chooses_all_whisper_languages_and_handles_gigaam_separately() {
        let codes = [
            "", "ru", "en", "fr", "de", "es", "it", "pt", "uk", "pl", "zh", "ja", "ko", "tr", "ar",
        ];
        for (i, code) in codes.into_iter().enumerate() {
            assert_eq!(language(SpeechModel::WhisperSmall, i), code);
            assert_eq!(language(SpeechModel::WhisperTurbo, i), code);
            assert_eq!(language(SpeechModel::GigaAm3, i), "ru");
            assert_eq!(language(SpeechModel::GigaAm4, i), "");
        }
    }

    #[test]
    fn draft_batch_preserves_options_and_relinks_only_the_selected_missing_source() {
        let dir = tempfile::tempdir().unwrap();
        let store = Storage::new(dir.path().join("lib"));
        let mut lib = Library::default();
        let files = ["a.WAV", "b.mP3", "замена.wav", "ignored.txt"].map(|f| dir.path().join(f));
        for file in &files {
            std::fs::write(file, "fixture").unwrap();
        }
        assert!(prepare(&mut lib, &store, files.to_vec(), None, options()).is_err());
        assert!(lib.recordings.is_empty());
        let ids = prepare(&mut lib, &store, files[..2].to_vec(), None, options()).unwrap();
        assert_eq!(ids.len(), 2);
        let first = &mut lib.recordings[0];
        assert!(first.wants_minutes && first.diarize);
        assert_eq!(
            (first.status, first.language.as_str(), first.speaker_count),
            (Stage::Draft, "pl", Some(4))
        );
        first.status = Stage::Failed;
        first.failure = Some("file missing".into());
        first.title = "Custom".into();
        first.favorite = Some(true);
        std::fs::remove_file(&files[0]).unwrap();
        let other = lib.recordings[1].clone();
        let retry = Options {
            replacement: Some(files[2].clone()),
            ..options()
        };
        prepare(&mut lib, &store, vec![], Some(ids[0]), retry).unwrap();
        assert_eq!(lib.recordings[1], other);
        let first = &lib.recordings[0];
        assert_eq!(first.id, ids[0]);
        assert_eq!(first.title, "Custom");
        assert_eq!(first.favorite, Some(true));
        assert_eq!(first.source, files[2]);
        assert_eq!(first.failure, None);
        let start = Options {
            start: true,
            ..options()
        };
        assert!(prepare(&mut lib, &store, vec![], Some(ids[0]), start).is_err());
        assert_eq!(lib.recordings[0].status, Stage::Draft);
        lib.recordings[0].status = Stage::Ready;
        assert!(prepare(&mut lib, &store, vec![], Some(ids[0]), options()).is_err());
    }
}
