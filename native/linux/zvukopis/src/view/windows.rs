use super::*;

impl LibraryController {
    pub(super) fn has_auxiliary_work(&self) -> bool {
        !self.editors.borrow().is_empty()
            || self.preview_open.get()
            || !self.busy_files.borrow().is_empty()
            || !self.assistant.idle()
    }

    pub(super) fn can_close_library(self: &Rc<Self>) -> bool {
        if !self.has_auxiliary_work() {
            return true;
        }
        if self.preview_open.get() {
            return false;
        }
        if !self.busy_files.borrow().is_empty() {
            self.show_error(tr("Дождитесь завершения операции с файлом в другом окне."));
            return false;
        }
        if !self.assistant.idle() {
            self.confirm_assistant_exit();
            return false;
        }
        // Keep a detached editor with unsaved changes accessible.
        if let Some(editor) = self.editors.borrow().values().find(|e| !e.ready_to_leave()) {
            if let Some(w) = editor.root.root().and_downcast::<gtk::Window>() {
                w.present();
            }
            return false;
        }
        true
    }

    pub(super) fn present_existing(&self, id: Uuid) -> bool {
        if let Some(e) = self.editors.borrow().get(&id)
            && let Some(w) = e.root.root().and_downcast::<gtk::Window>()
        {
            w.present();
            return true;
        }
        false
    }

    pub(super) fn make_editor(self: &Rc<Self>, id: Uuid) -> Option<Rc<Editor>> {
        let editor = Editor::new(
            self.state.clone(),
            id,
            self.pages.width(),
            self.pages.height(),
            Rc::downgrade(self),
        )?;
        if let Some(at) = self.positions.borrow().get(&id) {
            editor.resume(*at);
        }
        Some(editor)
    }

    pub(super) fn embed(self: &Rc<Self>, editor: Rc<Editor>) {
        editor.set_window_mode(false);
        self.pages.add_named(&editor.root, Some("editor"));
        self.pages.set_visible_child_name("editor");
        *self.editor.borrow_mut() = Some(editor);
        if let Some(main) = self.pages.root().and_downcast::<gtk::Window>() {
            main.present();
        }
    }

    fn unembed(self: &Rc<Self>) {
        if let Some(e) = self.editor.take() {
            self.pages.set_visible_child_name("library");
            self.pages.remove(&e.root);
            self.refresh();
        }
    }

    pub(crate) fn editor_changed(self: &Rc<Self>, id: Uuid) {
        if self.editors.borrow().contains_key(&id) {
            self.refresh()
        }
    }

    pub(crate) fn close_editor(self: &Rc<Self>, editor: &Rc<Editor>) {
        if self.state.saving.get() {
            return;
        }
        if self.editors.borrow().contains_key(&editor.id) {
            if let Some(w) = editor.root.root().and_downcast::<gtk::Window>() {
                w.close();
            }
        } else {
            self.positions
                .borrow_mut()
                .insert(editor.id, editor.pause_at());
            self.unembed();
        }
    }

    pub(super) fn open_window(self: &Rc<Self>, id: Uuid) {
        if !self.state.saving.get()
            && !self.present_existing(id)
            && let Some(e) = self.make_editor(id)
        {
            self.detach(e);
        }
    }

    pub(crate) fn toggle_window(self: &Rc<Self>, e: &Rc<Editor>) {
        if self.state.saving.get() {
            return;
        }
        if !self.editors.borrow().contains_key(&e.id) {
            self.unembed();
            self.detach(e.clone());
        } else if self.editor.borrow().is_some() {
            self.show_error(tr("Сначала закройте редактор в основном окне."));
        } else if let Some(w) = e.root.root().and_downcast::<adw::ApplicationWindow>() {
            self.editors.borrow_mut().remove(&e.id);
            w.set_content(None::<&gtk::Widget>);
            self.embed(e.clone());
            w.destroy();
        }
    }

    fn detach(self: &Rc<Self>, editor: Rc<Editor>) {
        let Some(main) = self.pages.root().and_downcast::<adw::ApplicationWindow>() else {
            return;
        };
        let id = editor.id;
        let window = adw::ApplicationWindow::builder()
            .application(&main.application().unwrap())
            .default_width(1120)
            .default_height(820)
            .build();
        window.set_content(Some(&editor.root));
        editor.set_window_mode(true);
        editor.sync_window_title();
        self.editors.borrow_mut().insert(id, editor);
        let weak = Rc::downgrade(self);
        window.connect_close_request(move |win| {
            if let Some(owner) = weak.upgrade() {
                if owner.state.saving.get()
                    || owner
                        .editors
                        .borrow()
                        .get(&id)
                        .is_some_and(|e| !e.ready_to_leave())
                {
                    return glib::Propagation::Stop;
                }
                let closed = owner.editors.borrow_mut().remove(&id);
                if let Some(e) = closed {
                    owner.positions.borrow_mut().insert(id, e.pause_at());
                }
                win.set_content(None::<&gtk::Widget>);
                owner.refresh();
            }
            glib::Propagation::Proceed
        });
        // Not transient: the library and several different editors remain usable.
        let detached = window.downgrade();
        main.connect_destroy(move |_| {
            if let Some(w) = detached.upgrade() {
                w.destroy();
            }
        });
        window.present();
        if let Some(e) = self.editors.borrow().get(&id) {
            e.open_requested_minutes();
        }
    }

    fn release_track(&self, track: Option<Track>) {
        let Some(Track {
            id,
            media,
            rate,
            at,
        }) = track
        else {
            return;
        };
        media.pause();
        let at = if media.is_prepared() {
            (media.timestamp().max(0) as f64 * rate.get()).round() as i64
        } else {
            at
        };
        media.clear();
        self.positions.borrow_mut().insert(id, at);
        if let Some(e) = self.editors.borrow().get(&id) {
            e.resume(at);
        }
    }

    pub(super) fn preview(self: &Rc<Self>, id: Uuid) {
        if self.preview_open.replace(true) {
            return;
        }
        let d = adw::Dialog::builder().content_width(696).build();
        let state = Rc::new(PreviewState::default());
        let weak = Rc::downgrade(self);
        let session = state.clone();
        d.connect_closed(move |_| {
            if let Some(owner) = weak.upgrade() {
                owner.release_track(session.track.take());
                owner.preview_open.set(false);
                match session.choice.take() {
                    Some((id, true)) => owner.open_window(id),
                    Some((id, false)) => owner.open_record(id),
                    None => {}
                }
            }
        });
        if self.move_preview(&d, &state, id) {
            d.present(self.content.root().as_ref());
        } else {
            self.preview_open.set(false);
        }
    }
    fn move_preview(self: &Rc<Self>, d: &adw::Dialog, state: &Rc<PreviewState>, id: Uuid) -> bool {
        let (path, title, video, matched) = {
            let lib = self.state.library.borrow();
            let Some(r) = lib.recordings.iter().find(|r| r.id == id) else {
                return false;
            };
            let Some(path) = self.state.storage.copy(r).filter(|p| p.is_file()) else {
                self.show_error(tr("Файл записи недоступен."));
                return false;
            };
            let found = first_match(r, &self.query.borrow())
                .map(|(i, p)| (i, (p.start * 1e6).round() as i64));
            (
                path,
                r.title.clone(),
                r.media.as_ref().is_some_and(|m| m.video),
                found,
            )
        };
        self.release_track(state.track.take());
        let media = crate::playback::stream();
        let saved = self
            .editors
            .borrow()
            .get(&id)
            .map(|e| e.pause_at())
            .or_else(|| self.positions.borrow().get(&id).copied());
        let at = matched.map(|(_, at)| at).or(saved).unwrap_or_default();
        d.set_title(&title);
        d.set_content_height(if video { 502 } else { 382 });
        let toolbar = adw::ToolbarView::new();
        let header = adw::HeaderBar::new();
        let nav = gtk::Box::new(gtk::Orientation::Horizontal, 4);
        let prev = crate::playback::icon("go-previous-symbolic", "Предыдущая запись");
        let next = crate::playback::icon("go-next-symbolic", "Следующая запись");
        for (btn, step) in [(&prev, -1), (&next, 1)] {
            let weak = Rc::downgrade(self);
            let dialog = d.downgrade();
            let session = state.clone();
            btn.set_sensitive(self.gallery.item_count() > 1);
            btn.connect_clicked(move |_| {
                let (Some(c), Some(dialog)) = (weak.upgrade(), dialog.upgrade()) else {
                    return;
                };
                let ids = c.gallery.visible_ids();
                let Some(position) = ids.iter().position(|uid| *uid == id) else {
                    return;
                };
                let target = {
                    let lib = c.state.library.borrow();
                    let lookup: HashMap<_, _> = lib.recordings.iter().map(|r| (r.id, r)).collect();
                    (1..ids.len())
                        .map(|offset| {
                            let index = (position as isize + step * offset as isize)
                                .rem_euclid(ids.len() as isize);
                            ids[index as usize]
                        })
                        .find(|uid| {
                            lookup
                                .get(uid)
                                .and_then(|r| c.state.storage.copy(r))
                                .is_some_and(|p| p.is_file())
                        })
                };
                if let Some(target) = target {
                    c.move_preview(&dialog, &session, target);
                } else {
                    c.show_error(tr("Других доступных записей нет."));
                }
            });
            nav.append(btn);
        }
        let keys = gtk::EventControllerKey::new();
        keys.connect_key_pressed(move |_, key, _, _| {
            match key {
                gtk::gdk::Key::Up => prev.emit_clicked(),
                gtk::gdk::Key::Down => next.emit_clicked(),
                _ => return glib::Propagation::Proceed,
            }
            glib::Propagation::Stop
        });
        toolbar.add_controller(keys);
        header.pack_start(&nav);
        let reveal = super::source::folder_button(&path, "Показать в папке");
        reveal.set_icon_name("folder-open-symbolic");
        reveal.set_tooltip_text(Some(tr("Показать в папке")));
        header.pack_end(&reveal);
        toolbar.add_top_bar(&header);
        let body = gtk::Box::new(gtk::Orientation::Vertical, 14);
        body.set_margin_start(18);
        body.set_margin_end(18);
        body.set_margin_top(8);
        body.set_margin_bottom(18);
        let rate = Rc::new(Cell::new(1.));
        if video {
            let player = gtk::Video::new();
            crate::playback::control(&player);
            player.set_media_stream(Some(&media));
            player.set_vexpand(true);
            body.append(&crate::playback::captions(
                &player,
                &media,
                &self.state,
                id,
                rate.clone(),
            ));
        } else {
            let waveform =
                crate::playback::audio(&media, self.state.storage.wave(id), rate.clone());
            waveform.set_vexpand(true);
            body.append(&waveform);
        }
        let actions = gtk::Box::new(gtk::Orientation::Horizontal, 10);
        actions.set_halign(gtk::Align::Center);
        let open = gtk::Button::with_label(tr("Открыть редактор"));
        open.add_css_class("suggested-action");
        let detached = gtk::Button::with_label(tr("В новом окне"));
        actions.append(&open);
        actions.append(&detached);
        let next = state.choice.clone();
        for (button, window) in [(open, false), (detached, true)] {
            let weak = d.downgrade();
            let choice = next.clone();
            button.connect_clicked(move |_| {
                if let Some(d) = weak.upgrade() {
                    choice.set(Some((id, window)));
                    d.close();
                }
            });
        }
        let play = gtk::Button::with_label(tr("В начало"));
        let stream = media.clone();
        play.connect_clicked(move |_| stream.seek(0));
        let controls = crate::playback::controls(&media, &play, rate.clone());
        controls.append(&crate::playback::speed_menu(
            &media,
            &self.state,
            id,
            rate.clone(),
        ));
        body.append(&controls);
        if let Some(record) = self
            .state
            .library
            .borrow()
            .recordings
            .iter()
            .find(|r| r.id == id && !r.transcript.phrases.is_empty())
        {
            let list = gtk::StringList::new(&[tr("Перейти к реплике…")]);
            let mut times = Vec::new();
            for p in &record.transcript.phrases {
                list.append(&format!(
                    "{}  ·  {}",
                    zvuk_core::export::clock(p.start, false),
                    p.text.replace('\n', " ")
                ));
                times.push(p.start);
            }
            let picker = gtk::DropDown::new(Some(list), None::<gtk::Expression>);
            picker.set_enable_search(true);
            if let Some((i, _)) = matched {
                picker.set_selected(i as u32 + 1);
            }
            let speed = rate.clone();
            let stream = media.clone();
            picker.connect_selected_notify(move |b| {
                if let Some(i) = b.selected().checked_sub(1)
                    && let Some(at) = times.get(i as usize)
                {
                    crate::playback::resume(&stream, (at * 1e6 / speed.get()).round() as i64);
                    crate::playback::play(&stream);
                }
            });
            body.append(&picker);
        }
        body.append(&actions);
        toolbar.set_content(Some(&body));
        state.track.replace(Some(Track {
            id,
            at,
            media: media.clone(),
            rate,
        }));
        d.set_child(Some(&toolbar));
        crate::playback::resume(&media, at);
        media.set_filename(Some(path));
        true
    }
}

#[derive(Default)]
struct PreviewState {
    track: RefCell<Option<Track>>,
    choice: Rc<Cell<Option<(Uuid, bool)>>>,
}

struct Track {
    id: Uuid,
    media: gtk::MediaFile,
    rate: Rc<Cell<f64>>,
    at: i64,
}
