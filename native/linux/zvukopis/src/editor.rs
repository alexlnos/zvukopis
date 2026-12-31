use crate::AppState;
use crate::history::{Action, Change, History};
use crate::playback;
use crate::preferences::{english, tr};
use adw::prelude::*;
use gtk::{gio, glib};
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use uuid::Uuid;
use zvuk_core::{ExportFormat, ExportOptions, Recording, Stage};
mod actions;
mod assistant;
pub(crate) use assistant::assistant_connection;
mod review;
mod timeline;
mod voices;
pub(crate) use voices::profiles;

pub struct Editor {
    state: Rc<AppState>,
    pub id: Uuid,
    pub root: gtk::Box,
    title: gtk::Entry,
    status: gtk::Label,
    line_title: gtk::Label,
    speaker_choice: gtk::DropDown,
    notice: gtk::Label,
    analyze: gtk::Button,
    transcribe: gtk::Button,
    save: gtk::Button,
    export_button: gtk::Button,
    undo: gtk::Button,
    redo: gtk::Button,
    search: gtk::SearchEntry,
    matches: RefCell<Vec<u32>>,
    found: gtk::Label,
    next: gtk::Button,
    previous: gtk::Button,
    list: gtk::ListView,
    follow: gtk::ToggleButton,
    active: Cell<Option<usize>>,
    current: Cell<Option<usize>>,
    loading: Cell<bool>,
    speaker: gtk::Entry,
    text: gtk::TextView,
    format: gtk::DropDown,
    media: gtk::MediaFile,
    rate: Rc<Cell<f64>>,

    timeline: gtk::DrawingArea,
    timeline_tools: timeline::Tools,
    player: gtk::Stack,
    selection: gtk::SingleSelection,
    model: gio::ListStore,
    history: RefCell<History>,
    owner: std::rc::Weak<crate::view::LibraryController>,
    window_button: gtk::Button,
    assistant_buttons: [gtk::Button; 2],
}
impl Editor {
    pub fn new(
        state: Rc<AppState>,
        id: Uuid,
        width: i32,
        height: i32,
        owner: std::rc::Weak<crate::view::LibraryController>,
    ) -> Option<Rc<Self>> {
        if !state.library.borrow().recordings.iter().any(|r| r.id == id) {
            return None;
        }
        let root = gtk::Box::new(gtk::Orientation::Vertical, 0);
        let header = adw::HeaderBar::new();
        header.add_css_class("titlebar");
        let back = playback::icon("go-previous-symbolic", "К медиатеке");
        back.add_css_class("flat");
        let title = gtk::Entry::new();
        title.set_hexpand(true);
        title.set_placeholder_text(Some(tr("Название записи")));
        title.update_property(&[gtk::accessible::Property::Label(tr("Название записи"))]);
        title.add_css_class("editor-title");
        let save_title = playback::icon("document-save-symbolic", "Сохранить название");
        let undo = playback::icon("edit-undo-symbolic", "Отменить правку");
        undo.add_css_class("flat");
        let redo = playback::icon("edit-redo-symbolic", "Вернуть правку");
        redo.add_css_class("flat");
        let export = gtk::Button::with_label(tr("Экспорт"));
        export.add_css_class("suggested-action");
        let format = gtk::DropDown::from_strings(&["TXT", "SRT", "VTT", "JSON"]);
        format.update_property(&[gtk::accessible::Property::Label("Формат экспорта")]);
        let name_box = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        name_box.set_hexpand(true);
        name_box.append(&back);
        name_box.append(&title);
        name_box.append(&save_title);
        name_box.append(&undo);
        name_box.append(&redo);
        name_box.append(&format);
        name_box.append(&export);
        header.set_title_widget(Some(&name_box));
        root.append(&header);

        let media = playback::stream();
        let rate = Rc::new(Cell::new(1.));
        let player = gtk::Box::new(gtk::Orientation::Vertical, 14);
        player.add_css_class("player");
        let playback = gtk::Stack::new();
        playback.set_hhomogeneous(false);
        playback.set_vhomogeneous(false);
        let video = gtk::Video::new();
        playback::control(&video);
        video.set_height_request((height - 490).clamp(164, 264));
        video.set_hexpand(true);
        video.set_media_stream(Some(&media));
        playback.add_named(
            &playback::captions(&video, &media, &state, id, rate.clone()),
            Some("video"),
        );
        let missing = gtk::Label::new(Some(
            "Файл записи недоступен. Проверьте исходный файл или повторите импорт.",
        ));
        missing.set_wrap(true);
        missing.set_margin_top(24);
        missing.set_margin_bottom(24);
        playback.add_named(&missing, Some("missing"));
        player.append(&playback);
        let play = gtk::Button::with_label(tr("С фразы"));
        player.append(&playback::controls(&media, &play, rate.clone()));
        let follow = gtk::ToggleButton::with_label(tr("Следить за текстом"));
        follow.set_active(crate::preferences::read(&state).follow);
        let commands = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        commands.add_css_class("editing-commands");
        let edit = gtk::MenuButton::builder().label(tr("Монтаж")).build();
        let tracks = gtk::MenuButton::builder().label(tr("Спикеры")).build();
        edit.set_hexpand(true);
        tracks.set_hexpand(true);
        follow.set_hexpand(true);
        commands.append(&edit);
        commands.append(&tracks);
        commands.append(&follow);
        player.append(&commands);
        player.append(&gtk::Separator::new(gtk::Orientation::Horizontal));

        let line_title = heading(tr("Реплика"));
        player.append(&line_title);
        let speaker_choice = gtk::DropDown::from_strings(&[]);
        speaker_choice.update_property(&[gtk::accessible::Property::Label("Кто говорит")]);
        let names = gtk::SignalListItemFactory::new();
        names.connect_setup(|_, obj| {
            let label = gtk::Label::new(None);
            label.set_xalign(0.);
            label.set_max_width_chars(12);
            label.set_ellipsize(gtk::pango::EllipsizeMode::End);
            obj.downcast_ref::<gtk::ListItem>()
                .unwrap()
                .set_child(Some(&label));
        });
        names.connect_bind(|_, obj| {
            let item = obj.downcast_ref::<gtk::ListItem>().unwrap();
            if let Some(label) = item.child().and_downcast::<gtk::Label>()
                && let Some(name) = item.item().and_downcast::<gtk::StringObject>()
            {
                label.set_text(&name.string());
                label.set_tooltip_text(Some(&name.string()));
            }
        });
        speaker_choice.set_factory(Some(&names));
        let speaker = gtk::Entry::new();
        speaker.set_placeholder_text(Some(tr("Имя спикера")));
        speaker.set_tooltip_text(Some("Имя изменится для всех реплик этого спикера"));
        speaker.update_property(&[gtk::accessible::Property::Label("Имя спикера")]);
        let choices = gtk::Box::new(gtk::Orientation::Horizontal, 10);
        choices.set_homogeneous(true);
        for (caption, field) in [
            ("Кто говорит", speaker_choice.upcast_ref::<gtk::Widget>()),
            ("Имя спикера", speaker.upcast_ref()),
        ] {
            let group = gtk::Box::new(gtk::Orientation::Vertical, 6);
            let label = gtk::Label::new(Some(tr(caption)));
            label.set_xalign(0.);
            label.add_css_class("secondary");
            group.append(&label);
            group.append(field);
            choices.append(&group);
        }
        player.append(&choices);
        let text = gtk::TextView::new();
        text.set_wrap_mode(gtk::WrapMode::WordChar);
        text.update_property(&[gtk::accessible::Property::Label("Текст реплики")]);
        text.set_left_margin(12);
        text.set_right_margin(12);
        text.set_top_margin(10);
        text.set_bottom_margin(10);
        let edit_box = gtk::ScrolledWindow::builder()
            .child(&text)
            .min_content_height(112)
            .hscrollbar_policy(gtk::PolicyType::Never)
            .build();
        edit_box.add_css_class("phrase-input");
        let save = gtk::Button::with_label(tr("Сохранить реплику"));
        save.add_css_class("action-button");
        player.append(&edit_box);
        player.append(&save);

        let status = gtk::Label::new(None);
        status.set_xalign(0.0);
        status.add_css_class("secondary");
        status.set_wrap(true);
        let right = gtk::Box::new(gtk::Orientation::Vertical, 12);
        right.add_css_class("transcript-panel");
        let head = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let info = gtk::Box::new(gtk::Orientation::Vertical, 4);
        info.set_hexpand(true);
        info.append(&heading(tr("Расшифровка")));
        info.append(&status);
        head.append(&info);
        let analyze = gtk::Button::with_label(tr("Разделить по спикерам"));
        analyze.set_valign(gtk::Align::Center);
        head.append(&analyze);
        let transcribe = gtk::Button::with_label(tr("Расшифровать"));
        transcribe.set_valign(gtk::Align::Center);
        transcribe.add_css_class("suggested-action");
        head.append(&transcribe);
        right.append(&head);
        let assistant = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        let minutes = gtk::Button::with_label(tr("Протокол"));
        let chat = gtk::Button::with_label(tr("Чат"));
        let detach = gtk::Button::with_label(tr("В отдельном окне"));
        assistant.append(&minutes);
        assistant.append(&chat);
        assistant.append(&detach);
        right.append(&assistant);
        let find = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        let search = gtk::SearchEntry::new();
        search.set_hexpand(true);
        search.set_placeholder_text(Some(crate::preferences::tr("Найти в расшифровке")));
        search.set_tooltip_text(Some("Найти в расшифровке (Ctrl+F)"));
        let found = gtk::Label::new(None);
        let previous = playback::icon("go-up-symbolic", "Предыдущее совпадение");
        let next = playback::icon("go-down-symbolic", "Следующее совпадение");
        find.append(&search);
        find.append(&found);
        find.append(&previous);
        find.append(&next);
        right.append(&find);
        let notice = gtk::Label::new(None);
        notice.set_xalign(0.);
        notice.set_wrap(true);
        notice.add_css_class("accent");
        notice.set_visible(false);
        right.append(&notice);

        let model = gio::ListStore::new::<glib::BoxedAnyObject>();
        let selection = gtk::SingleSelection::new(Some(model.clone()));
        selection.set_autoselect(false);
        selection.set_can_unselect(true);
        let factory = gtk::SignalListItemFactory::new();
        factory.connect_setup(|_, item| {
            item.downcast_ref::<gtk::ListItem>()
                .unwrap()
                .set_child(Some(&phrase_row()));
        });
        factory.connect_bind({
            let state = state.clone();
            move |_, item| {
                let item = item.downcast_ref::<gtk::ListItem>().unwrap();
                let Some(index) = item
                    .item()
                    .and_downcast::<glib::BoxedAnyObject>()
                    .map(|object| *object.borrow::<u32>())
                else {
                    return;
                };
                let library = state.library.borrow();
                let Some(transcript) = library
                    .recordings
                    .iter()
                    .find(|r| r.id == id)
                    .map(|r| &r.transcript)
                else {
                    return;
                };
                let Some(phrase) = transcript.phrases.get(index as usize) else {
                    return;
                };
                let row = item.child().and_downcast::<gtk::Box>().unwrap();
                row.set_widget_name(&format!("phrase-{index}"));
                let (meta, body) = (row.first_child(), row.last_child());
                if let Some(meta) = meta.and_downcast::<gtk::Label>() {
                    let time = zvuk_core::export::clock(phrase.start, false);
                    let name = transcript.label(phrase.speaker, false, english());
                    meta.set_label(&if name.is_empty() {
                        time
                    } else {
                        format!("{time} · {name}")
                    });
                }
                if let Some(body) = body.and_downcast::<gtk::Label>() {
                    body.set_text(&phrase.text);
                }
            }
        });
        let list = gtk::ListView::new(Some(selection.clone()), Some(factory));
        list.add_css_class("transcript");
        let scroll = gtk::ScrolledWindow::builder()
            .child(&list)
            .hscrollbar_policy(gtk::PolicyType::Never)
            .hexpand(true)
            .vexpand(true)
            .build();
        right.append(&scroll);
        let paned = gtk::Paned::new(gtk::Orientation::Horizontal);
        let left = gtk::ScrolledWindow::builder()
            .child(&player)
            // A long speaker name may be wider than the compact player.
            // Keep the transcript reachable when moving to a scaled monitor.
            .hscrollbar_policy(gtk::PolicyType::Automatic)
            .build();
        left.set_width_request(432);
        left.add_css_class("media-pane");
        paned.set_start_child(Some(&left));
        paned.set_end_child(Some(&right));
        paned.set_shrink_start_child(false);
        paned.set_shrink_end_child(false);
        paned.set_position((width * 2 / 5).clamp(385, 560));
        root.append(&paned);
        let timeline = gtk::DrawingArea::builder()
            .content_height(64)
            .focusable(true)
            .hexpand(true)
            .build();

        let editor = Rc::new(Self {
            state,
            id,
            root,
            title,
            status,
            line_title,
            speaker_choice,
            notice,
            analyze: analyze.clone(),
            transcribe: transcribe.clone(),
            save: save.clone(),
            export_button: export.clone(),
            undo: undo.clone(),
            redo: redo.clone(),
            search,
            matches: RefCell::default(),
            found,
            next: next.clone(),
            previous: previous.clone(),
            list,
            follow,
            active: Cell::new(None),
            current: Cell::new(None),
            loading: Cell::new(false),
            speaker,
            text,
            format,
            media,
            rate,

            timeline,
            timeline_tools: timeline::Tools::new(),
            selection,
            model,
            player: playback,
            history: RefCell::new(History::default()),
            owner,
            window_button: detach.clone(),
            assistant_buttons: [minutes.clone(), chat.clone()],
        });
        let bind = |button: &gtk::Button, action: fn(&Rc<Self>)| {
            let weak = Rc::downgrade(&editor);
            button.connect_clicked(move |_| {
                if let Some(editor) = weak.upgrade() {
                    action(&editor)
                }
            });
        };
        bind(&back, |e| {
            if e.ready_to_leave() {
                e.leave();
            }
        });
        bind(&play, |e| e.play_phrase());
        bind(&analyze, Self::analyze);
        bind(&transcribe, Self::transcribe_meeting);
        bind(&next, |e| e.jump(true));
        bind(&previous, |e| e.jump(false));
        bind(&save, Self::save_phrase);
        bind(&save_title, Self::save_title);
        bind(&undo, |e| e.apply_history(Action::Undo));
        bind(&redo, |e| e.apply_history(Action::Redo));
        bind(&export, Self::preview_export);
        bind(&minutes, |e| e.assistant(false));
        bind(&chat, |e| e.assistant(true));
        bind(&detach, |e| {
            if let Some(owner) = e.owner.upgrade() {
                owner.toggle_window(e);
            }
        });
        editor.actions(&edit, &tracks);
        editor.follow_playback();
        editor.setup_timeline();
        editor.bind_shortcuts();
        editor.selection.connect_selection_changed({
            let weak = Rc::downgrade(&editor);
            move |selection, _, _| {
                if let Some(editor) = weak.upgrade()
                    && let Some(index) = selection
                        .selected_item()
                        .and_downcast::<glib::BoxedAnyObject>()
                        .map(|object| *object.borrow::<u32>())
                {
                    if editor.loading.get() {
                        return;
                    }
                    if editor.has_draft() {
                        editor.loading.set(true);
                        selection.set_selected(editor.current.get().unwrap() as u32);
                        editor.loading.set(false);
                        editor.warn_draft();
                    } else {
                        editor.load_phrase(index as usize);
                    }
                }
            }
        });
        editor.title.set_text(&editor.record().title);
        editor.refresh_result();
        editor.refresh_assistant();
        Some(editor)
    }

    fn leave(self: &Rc<Self>) {
        if let Some(owner) = self.owner.upgrade() {
            owner.close_editor(self);
        }
    }

    pub fn set_window_mode(&self, detached: bool) {
        self.window_button.set_label(tr(if detached {
            "В основном окне"
        } else {
            "В отдельном окне"
        }));
    }

    pub fn pause_at(&self) -> i64 {
        self.media.pause();
        (self.media.timestamp().max(0) as f64 * self.rate.get()) as i64
    }

    pub fn resume(&self, at: i64) {
        playback::resume(&self.media, (at as f64 / self.rate.get()) as i64);
    }

    pub fn external_title(&self, previous: &str) {
        if self.title.text().as_str() == previous {
            self.sync_title();
        } else {
            self.sync_window_title();
            self.notice
                .set_text(tr("Название записи изменилось в другом окне."));
            self.notice.set_visible(true);
        }
    }

    fn sync_title(&self) {
        let title = self.record().title;
        self.title.set_text(&title);
        self.sync_window_title();
    }

    pub fn sync_window_title(&self) {
        let title = self.record().title;
        if self.root.parent().and_downcast::<gtk::Stack>().is_none()
            && let Some(w) = self.root.root().and_downcast::<gtk::Window>()
        {
            w.set_title(Some(&title));
        }
    }

    pub fn refresh_assistant(&self) {
        let Some(owner) = self.owner.upgrade() else {
            return;
        };
        for (chat, name, stop) in [
            (false, "Протокол", "Ход составления протокола…"),
            (true, "Чат", "Ход ответа…"),
        ] {
            let b = &self.assistant_buttons[usize::from(chat)];
            let (running, unread) = owner.assistant_status(self.id, chat);
            b.set_label(tr(if running { stop } else { name }));
            if unread {
                b.add_css_class("suggested-action");
            } else {
                b.remove_css_class("suggested-action");
            }
        }
    }

    fn record(&self) -> Recording {
        self.state
            .library
            .borrow()
            .recordings
            .iter()
            .find(|record| record.id == self.id)
            .expect("editor recording disappeared")
            .clone()
    }

    pub fn open_requested_minutes(self: &Rc<Self>) {
        let r = self.record();
        if r.status == Stage::Ready
            && r.wants_minutes
            && r.minutes.is_none()
            && !r.transcript.phrases.is_empty()
        {
            let weak = Rc::downgrade(self);
            glib::idle_add_local_once(move || {
                if let Some(editor) = weak.upgrade()
                    && editor.root.root().is_some()
                    && editor
                        .owner
                        .upgrade()
                        .is_some_and(|owner| !owner.assistant_status(editor.id, false).0)
                {
                    editor.assistant(false);
                }
            });
        }
    }

    fn transcribe_meeting(self: &Rc<Self>) {
        if self.ready_to_leave()
            && let Some(owner) = self.owner.upgrade()
        {
            owner.configure_in(self.id, &self.root);
        }
    }

    pub(crate) fn job_status(&self, message: &str) {
        self.status.set_text(message);
    }

    pub fn refresh_result(&self) {
        let record = self.record();
        if let Some(path) = self.state.storage.copy(&record).filter(|p| p.is_file()) {
            let video = record.media.as_ref().is_some_and(|m| m.video);
            if !video && self.player.child_by_name("audio").is_none() {
                let sound = playback::audio(
                    &self.media,
                    self.state.storage.wave(self.id),
                    self.rate.clone(),
                );
                self.player.add_named(&sound, Some("audio"));
            }
            self.player
                .set_visible_child_name(if video { "video" } else { "audio" });
            if self.media.file().is_none() {
                self.media.set_filename(Some(path));
            }
        } else {
            self.player.set_visible_child_name("missing");
        }
        let status = match record.status {
            Stage::Ready => status_text(&record.transcript),
            Stage::Failed => record
                .failure
                .clone()
                .unwrap_or_else(|| "Ошибка обработки".into()),
            Stage::Draft => "Черновик".into(),
            Stage::Cancelled => "Отменено".into(),
            _ => "Обработка…".into(),
        };
        self.status.set_text(&status);
        let queued = record.status == Stage::Queued || record.status.is_working();
        let captured = record.capture.is_some() && record.media.is_some();
        self.player.set_visible(!queued || captured);
        self.refresh_phrases(&record);
        if let Some(warning) = &record.failure
            && record.status == Stage::Ready
        {
            self.notice.set_text(warning);
            self.notice.set_visible(true);
        }
    }

    fn refresh_phrases(&self, record: &Recording) {
        self.update_overview(record);
        self.clear_timeline_selection();
        self.timeline.queue_draw();
        let selected = self.selection.selected();
        self.loading.set(true);
        self.current.set(None);
        self.model.remove_all();
        self.model.extend_from_slice(
            &(0..record.transcript.phrases.len() as u32)
                .map(glib::BoxedAnyObject::new)
                .collect::<Vec<_>>(),
        );
        self.text
            .set_sensitive(!record.transcript.phrases.is_empty());
        self.speaker
            .set_sensitive(!record.transcript.phrases.is_empty());
        self.speaker_choice
            .set_sensitive(!record.transcript.phrases.is_empty());
        self.analyze
            .set_sensitive(!record.transcript.phrases.is_empty() && record.media.is_some());
        self.export_button
            .set_sensitive(!record.transcript.phrases.is_empty());
        self.save
            .set_sensitive(!record.transcript.phrases.is_empty());
        self.loading.set(false);
        if selected != gtk::INVALID_LIST_POSITION
            && (selected as usize) < record.transcript.phrases.len()
        {
            self.selection.set_selected(selected);
        } else if !record.transcript.phrases.is_empty() {
            self.selection.set_selected(0);
        }
        if record.status == Stage::Ready {
            self.status.set_text(&status_text(&record.transcript));
        }
        let saved = record.capture.is_some()
            && record.media.is_some()
            && record.transcript.phrases.is_empty();
        self.analyze.set_visible(!saved);
        self.transcribe.set_visible(saved);
        if saved {
            let model = self
                .state
                .library
                .borrow()
                .selected_model
                .unwrap_or(zvuk_core::SpeechModel::GigaAm4);
            let installed = crate::jobs::model_path(model, &self.state.storage).is_ok();
            let idle = matches!(
                record.status,
                Stage::Ready | Stage::Failed | Stage::Cancelled
            );
            self.transcribe.set_sensitive(idle);
            if idle && !installed {
                self.status.set_text(tr("Запись сохранена. Для расшифровки установите и выберите модель в разделе «Модели»."));
            } else if record.status == Stage::Ready {
                self.status
                    .set_text(tr("Запись сохранена без расшифровки."));
            }
        }
        self.update_search();
        self.update_history();
    }

    fn load_phrase(&self, index: usize) {
        let library = self.state.library.borrow();
        let Some(record) = library.recordings.iter().find(|r| r.id == self.id) else {
            return;
        };
        let Some(phrase) = record.transcript.phrases.get(index) else {
            return;
        };
        self.loading.set(true);
        self.current.set(Some(index));
        self.clear_timeline_selection();
        self.timeline.queue_draw();
        self.notice.set_visible(false);
        self.line_title.set_text(&format!(
            "{} {}   ·   {} – {}",
            tr("Реплика"),
            index + 1,
            zvuk_core::export::clock(phrase.start, false),
            zvuk_core::export::clock(phrase.end, false)
        ));
        let choices = gtk::StringList::new(&[]);
        if record.transcript.names.is_empty() {
            choices.append(tr("Спикер 1"));
        }
        for n in 0..record.transcript.names.len() {
            choices.append(&record.transcript.label(n as i32, false, english()));
        }
        choices.append(tr("Новый спикер…"));
        self.speaker_choice.set_model(Some(&choices));
        self.speaker_choice.set_selected(phrase.speaker as u32);
        self.text.buffer().set_text(&phrase.text);
        self.speaker
            .set_text(&record.transcript.label(phrase.speaker, false, english()));
        self.loading.set(false);
    }

    fn bind_shortcuts(self: &Rc<Self>) {
        let weak = Rc::downgrade(self);
        self.speaker_choice.connect_selected_notify(move |field| {
            let Some(editor) = weak.upgrade().filter(|e| !e.loading.get()) else {
                return;
            };
            let n = field.selected() as usize;
            let lib = editor.state.library.borrow();
            if let Some(rec) = lib.recordings.iter().find(|r| r.id == editor.id) {
                if n < rec.transcript.names.len() {
                    editor
                        .speaker
                        .set_text(&rec.transcript.label(n as i32, false, english()));
                } else {
                    editor.speaker.set_text("");
                }
            }
        });
        let weak = Rc::downgrade(self);
        self.search.connect_search_changed(move |_| {
            if let Some(editor) = weak.upgrade() {
                editor.update_search()
            }
        });
        let weak = Rc::downgrade(self);
        self.search.connect_activate(move |_| {
            if let Some(editor) = weak.upgrade() {
                editor.jump(true)
            }
        });
        let weak = Rc::downgrade(self);
        self.title.connect_activate(move |_| {
            if let Some(editor) = weak.upgrade() {
                editor.save_title()
            }
        });
        let keys = gtk::EventControllerKey::new();
        keys.set_propagation_phase(gtk::PropagationPhase::Capture);
        let weak = Rc::downgrade(self);
        keys.connect_key_pressed(move |_, key, _, mods| {
            use gtk::gdk::{Key, ModifierType};
            let Some(e) = weak.upgrade() else {
                return glib::Propagation::Proceed;
            };
            if mods.contains(ModifierType::CONTROL_MASK) {
                match key {
                    Key::f => {
                        e.search.grab_focus();
                        e.search.select_region(0, -1);
                    }
                    Key::Return => e.save_phrase(),
                    Key::e if e.ready_to_leave() => e.export(ExportOptions::default()),
                    Key::z | Key::Z
                        if !e.has_draft() && e.title.text().as_str() == e.record().title =>
                    {
                        e.apply_history(if mods.contains(ModifierType::SHIFT_MASK) {
                            Action::Redo
                        } else {
                            Action::Undo
                        });
                    }
                    Key::t => {
                        e.title.grab_focus();
                        e.title.select_region(0, -1);
                    }
                    Key::r => {
                        e.text.grab_focus();
                    }
                    _ => return glib::Propagation::Proceed,
                }
            } else if key == Key::Escape && e.clear_timeline_selection() {
                e.timeline.grab_focus();
            } else if key == Key::Escape && e.has_draft() {
                if let Some(i) = e.current.get() {
                    e.load_phrase(i);
                }
            } else if key == Key::Escape && e.title.text().as_str() != e.record().title {
                e.title.set_text(&e.record().title);
            } else if key == Key::Escape && e.search.text().is_empty() {
                e.leave();
            } else {
                return glib::Propagation::Proceed;
            }
            glib::Propagation::Stop
        });
        self.root.add_controller(keys);
    }

    fn has_draft(&self) -> bool {
        let Some(i) = self.current.get() else {
            return false;
        };
        let library = self.state.library.borrow();
        let Some(record) = library.recordings.iter().find(|r| r.id == self.id) else {
            return false;
        };
        let Some(p) = record.transcript.phrases.get(i) else {
            return false;
        };
        let buf = self.text.buffer();
        buf.text(&buf.start_iter(), &buf.end_iter(), false).as_str() != p.text
            || self.speaker_choice.selected() as i32 != p.speaker
            || self.speaker.text().trim() != record.transcript.label(p.speaker, false, english())
    }

    fn warn_draft(&self) {
        self.notice
            .set_text("Сохраните правку реплики или нажмите Esc, чтобы её отменить.");
        self.notice.set_visible(true);
    }

    pub fn ready_to_leave(&self) -> bool {
        if self.has_draft() {
            self.warn_draft();
            return false;
        }
        let library = self.state.library.borrow();
        if library
            .recordings
            .iter()
            .any(|r| r.id == self.id && self.title.text().as_str() != r.title)
        {
            self.notice
                .set_text("Сохраните название клавишей Enter или нажмите Esc для отмены.");
            self.notice.set_visible(true);
            self.title.grab_focus();
            return false;
        }
        true
    }

    fn update_search(&self) {
        let query = self.search.text().trim().to_lowercase();
        let mut matches = self.matches.borrow_mut();
        matches.clear();
        if !query.is_empty() {
            let library = self.state.library.borrow();
            if let Some(r) = library.recordings.iter().find(|r| r.id == self.id) {
                matches.extend(
                    r.transcript
                        .phrases
                        .iter()
                        .enumerate()
                        .filter(|(_, p)| p.text.to_lowercase().contains(&query))
                        .map(|(i, _)| i as u32),
                );
            }
        }
        self.found.set_text(&matches.len().to_string());
        self.found.set_visible(!query.is_empty());
        self.next.set_sensitive(!matches.is_empty());
        self.previous.set_sensitive(!matches.is_empty());
    }

    fn jump(&self, forward: bool) {
        if self.has_draft() {
            self.warn_draft();
            return;
        }
        let matches = self.matches.borrow();
        if matches.is_empty() {
            return;
        }
        let selected = self.selection.selected();
        let pos = if forward {
            matches.iter().position(|&i| i > selected).unwrap_or(0)
        } else {
            matches
                .iter()
                .rposition(|&i| i < selected)
                .unwrap_or(matches.len() - 1)
        };
        self.found
            .set_text(&format!("{} из {}", pos + 1, matches.len()));
        self.selection.set_selected(matches[pos]);
        self.list
            .scroll_to(matches[pos], gtk::ListScrollFlags::NONE, None);
    }

    fn update_history(&self) {
        let history = self.history.borrow();
        self.undo
            .set_sensitive(history.pending(Action::Undo).is_some());
        self.redo
            .set_sensitive(history.pending(Action::Redo).is_some());
    }

    fn save_phrase(self: &Rc<Self>) {
        let index = self.selection.selected() as usize;
        let record = self.record();
        let Some(phrase) = record.transcript.phrases.get(index) else {
            return;
        };
        let text = self.text.buffer().text(
            &self.text.buffer().start_iter(),
            &self.text.buffer().end_iter(),
            false,
        );
        let speaker = self.speaker.text().trim().to_owned();
        let chosen = self.speaker_choice.selected() as i32;
        let mut names = record.transcript.names.clone();
        let assign = chosen != phrase.speaker
            || speaker != record.transcript.label(phrase.speaker, false, english());
        if assign {
            let i = chosen as usize;
            if i > names.len().max(1)
                || (!speaker.is_empty() && zvuk_core::studio::voice_name_key(&speaker).is_err())
            {
                show_error(&self.root, "Проверьте имя и номер спикера.");
                return;
            }
            if names.is_empty() {
                names.push(String::new());
            }
            if i == names.len() {
                names.push(String::new());
            }
            if speaker != record.transcript.label(chosen, false, english()) {
                names[i] = speaker;
            }
        }
        let same = text.as_str() == phrase.text;
        if same && !assign {
            return;
        }
        self.persist(
            Action::Edit,
            Change::Phrase {
                id: phrase.id,
                speaker: chosen,
                manual: if assign {
                    Some(true)
                } else {
                    phrase.manual_speaker
                },
                text: text.to_string(),
                starts: if same {
                    phrase.word_starts.clone()
                } else {
                    None
                },
                names,
                stale: true,
            },
        );
    }

    fn save_title(self: &Rc<Self>) {
        let title = self.title.text().trim().to_owned();
        if title.is_empty() || title == self.record().title {
            return;
        }
        self.persist(Action::Edit, Change::Title(title));
    }

    fn apply_history(self: &Rc<Self>, action: Action) {
        if !self.ready_to_leave() {
            return;
        }
        let pending = self.history.borrow().pending(action);
        if let Some(change) = pending {
            self.persist(action, change);
        }
    }

    fn suspend_editing(&self) {
        if let Some(window) = self.root.root().and_downcast::<adw::ApplicationWindow>() {
            gtk::prelude::GtkWindowExt::set_focus(&window, None::<&gtk::Widget>);
        }
        self.root.set_sensitive(false);
    }

    fn persist(self: &Rc<Self>, action: Action, change: Change) {
        let id = self.id;
        let editor = self.clone();
        editor.suspend_editing();
        self.state.commit(
            move |next| {
                let record = next
                    .recordings
                    .iter_mut()
                    .find(|r| r.id == id)
                    .ok_or("Запись больше недоступна.")?;
                change
                    .apply(record)
                    .ok_or_else(|| "Расшифровка изменилась.".to_owned())
            },
            move |result| {
                editor.root.set_sensitive(true);
                let inverse = match result {
                    Ok(change) => change,
                    Err(error) => {
                        show_error(&editor.root, &error);
                        return;
                    }
                };
                if let Some(owner) = editor.owner.upgrade() {
                    owner.editor_changed(editor.id);
                }
                let title_only = matches!(inverse, Change::Title(_));
                let affected = match &inverse {
                    Change::Range { index, .. } => Some(*index as u32),
                    _ => None,
                };
                editor.history.borrow_mut().committed(action, inverse);
                let record = editor.record();
                if title_only {
                    editor.sync_title();
                    editor.title.grab_focus();
                    editor.notice.set_visible(false);
                    editor.update_history();
                } else {
                    editor.refresh_phrases(&record);
                    if let Some(index) = affected {
                        editor.selection.set_selected(index);
                        editor
                            .list
                            .scroll_to(index, gtk::ListScrollFlags::NONE, None);
                    }
                    if !editor.restore_grip() {
                        editor.text.grab_focus();
                    }
                }
            },
        );
    }

    fn play_phrase(&self) {
        let index = self.selection.selected() as usize;
        let library = self.state.library.borrow();
        let Some(record) = library.recordings.iter().find(|r| r.id == self.id) else {
            return;
        };
        let Some(phrase) = record.transcript.phrases.get(index) else {
            return;
        };
        self.media
            .seek((phrase.start * 1_000_000.0 / self.rate.get()).round() as i64);
        playback::play(&self.media);
    }

    fn export(&self, mut options: ExportOptions) {
        let dialog = gtk::FileDialog::new();
        dialog.set_title(tr("Экспорт расшифровки"));
        let format = match self.format.selected() {
            1 => ExportFormat::Srt,
            2 => ExportFormat::Vtt,
            3 => ExportFormat::Json,
            _ => ExportFormat::Txt,
        };
        let extension = match format {
            ExportFormat::Srt => "srt",
            ExportFormat::Vtt => "vtt",
            ExportFormat::Json => "json",
            ExportFormat::Txt => "txt",
        };
        dialog.set_initial_name(Some(&format!("{}.{}", self.record().title, extension)));
        options.format = format;
        let record = self.record();
        let state = self.state.clone();
        let root = self.root.clone();
        let window = self.root.root().and_downcast::<adw::ApplicationWindow>();
        dialog.save(window.as_ref(), None::<&gio::Cancellable>, {
            move |result| {
                let Ok(file) = result else { return };
                let Some(path) = file.path() else { return };
                glib::spawn_future_local(async move {
                    let result = gio::spawn_blocking(move || -> zvuk_core::Result<()> {
                        let text = options.render(&record)?;
                        std::fs::write(path, text)?;
                        Ok(())
                    })
                    .await;
                    crate::preferences::metric(
                        &state,
                        "export",
                        matches!(result, Ok(Ok(()))),
                        None,
                    );
                    match result {
                        Ok(Ok(())) => {}
                        Ok(Err(error)) => show_error(&root, &error.to_string()),
                        Err(_) => show_error(&root, "Не удалось экспортировать расшифровку."),
                    }
                });
            }
        });
    }
}

impl Drop for Editor {
    fn drop(&mut self) {
        self.media.pause();
        self.media.clear();
    }
}

fn show_error(root: &impl IsA<gtk::Widget>, message: &str) {
    let dialog = adw::AlertDialog::new(
        Some(tr("Звукопись")),
        Some(tr(message
            .strip_prefix("invalid argument: ")
            .unwrap_or(message))),
    );
    dialog.add_response("ok", "OK");
    dialog.present(root.root().as_ref());
}

fn phrase_row() -> gtk::Box {
    let row = gtk::Box::new(gtk::Orientation::Vertical, 4);
    row.add_css_class("transcript-row");
    let meta = gtk::Label::new(None);
    meta.set_xalign(0.0);
    meta.set_ellipsize(gtk::pango::EllipsizeMode::End);
    meta.add_css_class("timecode");
    let body = gtk::Label::new(None);
    body.set_xalign(0.0);
    body.set_wrap(true);
    body.set_wrap_mode(gtk::pango::WrapMode::WordChar);
    row.append(&meta);
    row.append(&body);
    row
}

fn heading(value: &str) -> gtk::Label {
    let label = gtk::Label::new(Some(value));
    label.set_xalign(0.);
    label.add_css_class("title-3");
    label
}

fn status_text(text: &zvuk_core::Transcript) -> String {
    let speakers = text
        .names
        .iter()
        .filter(|n| n.as_str() != zvuk_core::UNASSIGNED)
        .count();
    if speakers == 0 {
        return format!("{}: {}", tr("Реплик"), text.phrases.len());
    }
    format!(
        "{}: {}   ·   {}: {}",
        tr("Реплик"),
        text.phrases.len(),
        tr("Спикеров"),
        speakers
    )
}
