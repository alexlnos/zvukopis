use super::*;
use gtk::gdk;

type Command = (&'static str, fn(&Rc<Editor>));
fn menu(items: &[Command], owner: &Rc<Editor>, button: &gtk::MenuButton) {
    let pop = gtk::Popover::new();
    let content = gtk::Box::new(gtk::Orientation::Vertical, 3);
    for &(name, action) in items {
        let b = gtk::Button::with_label(tr(name));
        b.add_css_class("flat");
        let weak = Rc::downgrade(owner);
        let p = pop.downgrade();
        b.connect_clicked(move |_| {
            if let Some(p) = p.upgrade() {
                p.popdown();
            }
            if let Some(e) = weak.upgrade()
                && e.ready_to_leave()
            {
                action(&e);
            }
        });
        content.append(&b);
    }
    pop.set_child(Some(&content));
    button.set_popover(Some(&pop));
}

impl Editor {
    pub(super) fn actions(self: &Rc<Self>, edit: &gtk::MenuButton, tracks: &gtk::MenuButton) {
        menu(
            &[
                ("Разделить по курсору", Self::split),
                ("Объединить со следующей", Self::merge),
                ("Изменить границы…", Self::retime),
                ("Сохранить файл записи…", |e| {
                    e.copy_media()
                }),
            ],
            self,
            edit,
        );
        menu(
            &[
                ("Дорожки и объединение…", Self::merge_track),
                ("Разрешить авторазметку реплики", Self::unlock_speaker),
                ("Сохранить голос…", |e| e.voice(true)),
                ("Сравнить голос…", |e| e.voice(false)),
                ("Сравнить все голоса…", Self::compare_all),
                ("Знакомые голоса…", |e| {
                    super::voices::profiles(&e.state, &e.root)
                }),
            ],
            self,
            tracks,
        );
    }

    fn copy_media(&self) {
        if let Some(owner) = self.owner.upgrade() {
            owner.copy_media(self.id, &self.root);
        }
    }

    pub(super) fn follow_playback(self: &Rc<Self>) {
        let weak = Rc::downgrade(self);
        self.media.connect_timestamp_notify(move |media| {
            let Some(e) = weak.upgrade() else { return };
            if !e.follow.is_active()
                || e.loading.get()
                || e.timeline_tools.dragging()
                || e.has_draft()
            {
                return;
            }
            let at = media.timestamp() as f64 / 1e6 * e.rate.get();
            let library = e.state.library.borrow();
            let Some(r) = library.recordings.iter().find(|r| r.id == e.id) else {
                return;
            };
            let index = r.transcript.index_at(at);
            if let Some(i) = index
                && e.active.replace(index) != index
            {
                e.selection.set_selected(i as u32);
                e.list.scroll_to(i as u32, gtk::ListScrollFlags::NONE, None);
            }
            let mut child = e.list.first_child();
            while let Some(item) = child {
                if let Some(row) = item.first_child()
                    && let Some(body) = row.last_child().and_downcast::<gtk::Label>()
                    && let Some(n) = row
                        .widget_name()
                        .strip_prefix("phrase-")
                        .and_then(|s| s.parse::<usize>().ok())
                    && let Some(phrase) = r.transcript.phrases.get(n)
                {
                    if Some(n) == index
                        && let Some(starts) = &phrase.word_starts
                        && let Some(word) = starts.partition_point(|t| *t <= at).checked_sub(1)
                        && let Some(token) = phrase.text.split_whitespace().nth(word)
                    {
                        let a = token.as_ptr() as usize - phrase.text.as_ptr() as usize;
                        let b = a + token.len();
                        body.set_markup(&format!(
                            "{}<b><u>{}</u></b>{}",
                            glib::markup_escape_text(&phrase.text[..a]),
                            glib::markup_escape_text(token),
                            glib::markup_escape_text(&phrase.text[b..])
                        ));
                    } else if body.uses_markup() {
                        body.set_text(&phrase.text);
                    }
                }
                child = item.next_sibling();
            }
        });
        let scroll = gtk::EventControllerScroll::new(gtk::EventControllerScrollFlags::VERTICAL);
        let weak = Rc::downgrade(self);
        scroll.connect_scroll(move |_, _, _| {
            if let Some(e) = weak.upgrade() {
                e.follow.set_active(false);
            }
            glib::Propagation::Proceed
        });
        self.list.add_controller(scroll);
        let weak = Rc::downgrade(self);
        self.follow.connect_toggled(move |_| {
            if let Some(e) = weak.upgrade() {
                e.active.set(None);
            }
        });
    }

    fn split(self: &Rc<Self>) {
        let mut r = self.record();
        let now = self.media.timestamp() as f64 / 1e6 * self.rate.get();
        let Some(index) = r.transcript.index_at(now) else {
            show_error(&self.root, "Переместите курсор внутрь реплики.");
            return;
        };
        let previous = r.transcript.phrases[index].clone();
        if r.transcript.split(now).is_err() {
            show_error(
                &self.root,
                "Нужны два слова и не менее 0,15 с с каждой стороны курсора.",
            );
            return;
        }
        self.persist(
            Action::Edit,
            Change::range(index, &[previous], &r.transcript.phrases[index..index + 2]),
        );
    }
    fn merge(self: &Rc<Self>) {
        let Some(i) = self.current.get() else { return };
        self.merge_range(i..i + 2);
    }
    pub(super) fn merge_range(self: &Rc<Self>, range: std::ops::Range<usize>) {
        let i = range.start;
        let mut r = self.record();
        let Some(old) = r.transcript.phrases.get(range.clone()).map(|p| p.to_vec()) else {
            show_error(&self.root, "Это последняя реплика.");
            return;
        };
        if !r.transcript.merge(range) {
            return;
        }
        let change = Change::range(i, &old, &r.transcript.phrases[i..=i]);
        if old.len() == 2 {
            self.confirm(
                "Объединить две реплики?",
                "У объединённой реплики останется автор первой. Время начала и конца сохранится.",
                change,
            );
        } else {
            self.confirm(
                "Объединить выбранные реплики?",
                "Останется автор первой реплики.",
                change,
            );
        }
    }
    fn confirm(self: &Rc<Self>, title: &str, message: &str, change: Change) {
        let dialog = adw::AlertDialog::new(Some(tr(title)), Some(tr(message)));
        dialog.add_response("cancel", tr("Отмена"));
        dialog.set_close_response("cancel");
        dialog.add_response("yes", tr("Объединить"));
        let weak = Rc::downgrade(self);
        dialog.connect_response(Some("yes"), move |_, _| {
            if let Some(e) = weak.upgrade() {
                e.persist(Action::Edit, change.clone());
            }
        });
        dialog.present(self.root.root().as_ref());
    }
    fn retime(self: &Rc<Self>) {
        let Some(i) = self.current.get() else { return };
        let r = self.record();
        let Some(m) = r.media else { return };
        let text = r.transcript;
        let p = &text.phrases[i];
        let a = gtk::SpinButton::with_range(0., m.duration, 0.001);
        let b = gtk::SpinButton::with_range(0., m.duration, 0.001);
        a.set_value(p.start);
        b.set_value(p.end);
        let controls = gtk::Box::new(gtk::Orientation::Vertical, 6);
        for (label, spin) in [("Начало, с", &a), ("Конец, с", &b)] {
            controls.append(&gtk::Label::new(Some(tr(label))));
            controls.append(spin);
        }
        let dialog = adw::AlertDialog::new(Some(tr("Время реплики")), None);
        dialog.set_extra_child(Some(&controls));
        dialog.add_response("cancel", "Отмена");
        dialog.set_close_response("cancel");
        dialog.add_response("save", tr("Сохранить"));
        let weak = Rc::downgrade(self);
        dialog.connect_response(Some("save"), move |_, _| {
            if let Some(e) = weak.upgrade() {
                let mut copy = text.clone();
                if copy.retime(i, a.value(), b.value(), m.duration).is_err() {
                    show_error(
                        &e.root,
                        "Проверьте границы: от 0,12 с без перекрытия соседних реплик.",
                    );
                    return;
                }
                e.persist(
                    Action::Edit,
                    Change::range(i, &text.phrases[i..=i], &copy.phrases[i..=i]),
                );
            }
        });
        dialog.present(self.root.root().as_ref());
    }
    fn unlock_speaker(self: &Rc<Self>) {
        let Some(index) = self.current.get() else {
            return;
        };
        let mut r = self.record();
        let Some(phrase) = r.transcript.phrases.get_mut(index) else {
            return;
        };
        if phrase.manual_speaker != Some(true) {
            show_error(&self.root, tr("Эта реплика уже участвует в авторазметке."));
            return;
        }
        phrase.manual_speaker = Some(false);
        self.persist(
            Action::Edit,
            Change::phrase(&r, &r.transcript.phrases[index]),
        );
    }

    fn merge_track(self: &Rc<Self>) {
        let Some(i) = self.current.get() else { return };
        let text = self.record().transcript;
        let from = text.phrases[i].speaker;
        let list = gtk::StringList::new(&[]);
        for j in 0..text.names.len() {
            let mut seconds = 0.;
            let mut lines = 0;
            for p in text.phrases.iter().filter(|p| p.speaker == j as i32) {
                seconds += p.end - p.start;
                lines += 1;
            }
            list.append(&format!(
                "{} · {} · реплик: {lines}",
                text.label(j as i32, false, english()),
                zvuk_core::export::clock(seconds, false)
            ));
        }
        if list.n_items() < 2 {
            show_error(&self.root, "Для объединения нужны две дорожки.");
            return;
        }
        let targets = gtk::DropDown::new(Some(list), None::<gtk::Expression>);
        targets.set_selected(u32::from(from == 0));
        let d = adw::AlertDialog::new(
            Some("Объединить дорожки"),
            Some(&format!(
                "Перенести все реплики «{}» к выбранному спикеру?",
                text.label(from, false, false)
            )),
        );
        let summary = gtk::Label::new(None);
        let panel = gtk::Box::new(gtk::Orientation::Vertical, 8);
        panel.append(&targets);
        panel.append(&summary);
        let counts = text
            .phrases
            .iter()
            .fold(std::collections::HashMap::new(), |mut map, p| {
                *map.entry(p.speaker).or_insert(0usize) += 1;
                map
            });
        d.set_extra_child(Some(&panel));
        d.add_response("cancel", tr("Отмена"));
        d.set_close_response("cancel");
        d.add_response("merge", tr("Объединить"));
        let dialog = d.downgrade();
        let update = move |picker: &gtk::DropDown| {
            let target = picker.selected() as i32;
            if let Some(dialog) = dialog.upgrade() {
                dialog.set_response_enabled("merge", target != from);
            }
            let a = counts.get(&from).copied().unwrap_or(0);
            let b = counts.get(&target).copied().unwrap_or(0);
            summary.set_visible(from != target);
            summary.set_text(&format!(
                "{}  {a} + {b} = {}",
                tr("Реплик после объединения"),
                a + b
            ));
        };
        update(&targets);
        targets.connect_selected_notify(update);
        let weak = Rc::downgrade(self);
        d.connect_response(Some("merge"), move |_, _| {
            if let Some(e) = weak.upgrade() {
                let mut copy = text.clone();
                if copy
                    .merge_speaker(from, targets.selected() as i32, true)
                    .is_some()
                {
                    e.persist(
                        Action::Edit,
                        Change::Voices {
                            count: None,
                            speakers: copy.phrases.iter().map(|p| (p.id, p.speaker)).collect(),
                            manual: Some(copy.phrases.iter().map(|p| p.manual_speaker).collect()),
                            names: copy.names,
                            diarize: true,
                            stale: true,
                        },
                    );
                }
            }
        });
        d.present(self.root.root().as_ref());
    }
    pub(super) fn preview_export(self: &Rc<Self>) {
        if !self.ready_to_leave() {
            return;
        }
        let panel = gtk::Box::new(gtk::Orientation::Vertical, 8);
        let names = gtk::CheckButton::with_label(tr("Имена спикеров"));
        let time = gtk::CheckButton::with_label(tr("Время"));
        let clean = gtk::CheckButton::with_label(tr("Убрать слова-паразиты"));
        let format = match self.format.selected() {
            1 => ExportFormat::Srt,
            2 => ExportFormat::Vtt,
            3 => ExportFormat::Json,
            _ => ExportFormat::Txt,
        };
        time.set_active(true);
        time.set_sensitive(!format.timed());
        names.set_active(true);
        for c in [&names, &time, &clean] {
            panel.append(c);
        }
        let preview = gtk::TextView::builder()
            .editable(false)
            .wrap_mode(gtk::WrapMode::WordChar)
            .build();
        panel.append(
            &gtk::ScrolledWindow::builder()
                .child(&preview)
                .min_content_height(230)
                .min_content_width(440)
                .build(),
        );
        let options = Rc::new(RefCell::new(ExportOptions {
            format,
            english: english(),
            ..Default::default()
        }));
        let d = adw::AlertDialog::new(Some(tr("Экспорт расшифровки")), None);
        d.set_extra_child(Some(&panel));
        d.add_response("cancel", tr("Отмена"));
        d.set_close_response("cancel");
        d.add_response("copy", tr("Копировать"));
        d.add_response("save", tr("Сохранить…"));
        let refresh = Rc::new({
            let options = options.clone();
            let preview = preview.downgrade();
            let dialog = d.downgrade();
            let generation = Rc::new(Cell::new(0u64));
            let record = std::sync::Arc::new(self.record());
            let names = names.downgrade();
            let time = time.downgrade();
            let clean = clean.downgrade();
            move || {
                if let (Some(n), Some(t), Some(c)) =
                    (names.upgrade(), time.upgrade(), clean.upgrade())
                {
                    let mut opts = options.borrow_mut();
                    opts.speakers = n.is_active();
                    opts.timecodes = t.is_active();
                    opts.clean = c.is_active();
                    let Some(dialog) = dialog.upgrade() else {
                        return;
                    };
                    dialog.set_response_enabled("save", false);
                    dialog.set_response_enabled("copy", false);
                    let opts = opts.clone();
                    let generation = generation.clone();
                    let tick = generation.get() + 1;
                    generation.set(tick);
                    let row = record.clone();
                    let preview = preview.clone();
                    glib::spawn_future_local(async move {
                        let result = gio::spawn_blocking(move || opts.render(&row)).await;
                        if generation.get() != tick {
                            return;
                        }
                        let Some(view) = preview.upgrade() else {
                            return;
                        };
                        match result {
                            Ok(Ok(text)) => {
                                view.buffer().set_text(&text);
                                dialog.set_response_enabled("save", true);
                                dialog.set_response_enabled("copy", true);
                            }
                            _ => view
                                .buffer()
                                .set_text(tr("Не удалось подготовить экспорт.")),
                        }
                    });
                }
            }
        });
        refresh();
        for check in [&names, &time, &clean] {
            let update = refresh.clone();
            check.connect_toggled(move |_| update());
        }
        let e = self.clone();
        d.connect_response(None, move |_, which| match which {
            "copy" => {
                let b = preview.buffer();
                if let Some(display) = gdk::Display::default() {
                    display
                        .clipboard()
                        .set_text(&b.text(&b.start_iter(), &b.end_iter(), false));
                }
            }
            "save" => e.export(options.borrow().clone()),
            _ => {}
        });
        d.present(self.root.root().as_ref());
    }
}
