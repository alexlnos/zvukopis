use super::*;
use serde_json::json;
use std::io::Write;
use std::process::{Command, Stdio};

#[path = "connection.rs"]
mod connection;
pub(crate) use connection::assistant_connection;
use connection::{Connection, credentials};

fn show_text(text: &str, height: i32) -> gtk::ScrolledWindow {
    let view = gtk::TextView::builder()
        .editable(false)
        .wrap_mode(gtk::WrapMode::WordChar)
        .left_margin(10)
        .right_margin(10)
        .top_margin(10)
        .bottom_margin(10)
        .build();
    view.buffer().set_text(text);
    gtk::ScrolledWindow::builder()
        .min_content_width(462)
        .min_content_height(height)
        .child(&view)
        .build()
}

// Keep citations in the order of the result, including repeated references
// in separate answers. Edits can remove a phrase, so only resolve live IDs.
fn assistant_history(record: &Recording, chat: bool) -> (String, Vec<(String, u32)>) {
    use std::collections::{HashMap, HashSet};
    let phrases = &record.transcript.phrases;
    let positions: HashMap<_, _> = phrases.iter().enumerate().map(|(i, p)| (p.id, i)).collect();
    let mut result = String::new();
    let mut links = Vec::new();
    let mut cite = |label: &str, ids: &[Uuid]| {
        let mut seen = HashSet::new();
        for id in ids {
            if let Some(&i) = positions.get(id)
                && seen.insert(*id)
            {
                let clock = zvuk_core::export::clock(phrases[i].start, false);
                links.push((format!("{label}  ·  {clock}"), i as u32));
            }
        }
    };
    if chat {
        for (i, entry) in record
            .chat
            .as_deref()
            .unwrap_or_default()
            .iter()
            .enumerate()
            .rev()
        {
            let label = format!("{} {}", tr("Ответ"), i + 1);
            result.push_str(&format!(
                "{} · {}\n{label}\n{}\n\n",
                tr("Вы"),
                entry.question,
                entry.answer
            ));
            cite(&label, &entry.phrase_ids);
        }
    } else if let Some(minutes) = &record.minutes {
        if record.minutes_stale {
            result.push_str(tr("Расшифровка изменилась. Проверьте предыдущий протокол."));
            result.push_str("\n\n");
        }
        result.push_str(&minutes.summary);
        for (i, decision) in minutes.decisions.iter().enumerate() {
            result.push_str(&format!("\n\n{} {}\n{decision}", tr("Решение"), i + 1));
        }
        for (i, task) in minutes.tasks.iter().enumerate() {
            let text = format!("{}  {}  {}", task.what, task.who, task.when);
            result.push_str(&format!(
                "\n\n{} {}\n{}",
                tr("Задача"),
                i + 1,
                text.trim_end()
            ));
        }
        for note in minutes.notes.iter().flatten() {
            let Ok(i) = usize::try_from(note.index) else {
                continue;
            };
            let label = match note.kind.as_str() {
                "decision" if i < minutes.decisions.len() => tr("Решение"),
                "task" if i < minutes.tasks.len() => tr("Задача"),
                _ => continue,
            };
            cite(&format!("{label} {}", i + 1), &note.phrase_ids);
        }
    }
    (result, links)
}

impl Editor {
    fn compare_sources(
        self: &Rc<Self>,
        d: &adw::Dialog,
        history: &str,
        links: Vec<(String, u32)>,
        jump: &gtk::Button,
    ) -> gtk::Box {
        let wide = self.root.width() >= 820;
        let panels = gtk::Box::new(
            if wide {
                gtk::Orientation::Horizontal
            } else {
                gtk::Orientation::Vertical
            },
            12,
        );
        panels.set_homogeneous(true);
        panels.set_vexpand(true);
        let height = if wide { 220 } else { 132 };
        let output = show_text(history.trim_end(), height);
        output.set_min_content_width(240);
        output.set_has_frame(true);
        panels.append(&output);
        let right = gtk::Box::new(gtk::Orientation::Vertical, 6);
        let controls = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        // Reuse the editor's virtualized rows but give the dialog its own selection.
        let selection = gtk::SingleSelection::new(Some(self.model.clone()));
        let list = gtk::ListView::new(Some(selection.clone()), self.list.factory());
        list.add_css_class("transcript");
        list.update_property(&[gtk::accessible::Property::Label(tr("Расшифровка"))]);
        if let Some((_, first)) = links.first() {
            let sources = gtk::StringList::new(&[]);
            for (label, _) in &links {
                sources.append(label);
            }
            let jump_to = gtk::DropDown::new(Some(sources), None::<gtk::Expression>);
            jump_to.set_hexpand(true);
            jump_to.update_property(&[gtk::accessible::Property::Label(tr("Источники"))]);
            selection.set_selected(*first);
            list.connect_map({
                let selected = selection.clone();
                move |list| list.scroll_to(selected.selected(), gtk::ListScrollFlags::NONE, None)
            });
            let links = Rc::new(links);
            jump_to.connect_selected_notify({
                let selected = selection.clone();
                let list = list.clone();
                let links = links.clone();
                move |menu| {
                    if let Some((_, i)) = links.get(menu.selected() as usize) {
                        selected.set_selected(*i);
                        list.scroll_to(*i, gtk::ListScrollFlags::NONE, None);
                    }
                }
            });
            selection.connect_selected_notify({
                let menu = jump_to.downgrade();
                move |selected| {
                    if let Some(menu) = menu.upgrade()
                        && let Some((_, i)) = links.get(menu.selected() as usize)
                        && *i != selected.selected()
                    {
                        menu.set_selected(gtk::INVALID_LIST_POSITION);
                    }
                }
            });
            controls.append(&jump_to);
        } else {
            let heading = gtk::Label::new(Some(tr("Расшифровка")));
            heading.set_xalign(0.);
            heading.set_hexpand(true);
            heading.add_css_class("heading");
            controls.append(&heading);
        }
        let play = gtk::Button::with_label(tr("С фразы"));
        play.set_sensitive(self.model.n_items() > 0 && self.media.file().is_some());
        play.connect_clicked({
            let editor = self.clone();
            let selected = selection.clone();
            move |_| {
                if editor.media.is_playing() {
                    editor.media.pause();
                    return;
                }
                let lib = editor.state.library.borrow();
                if let Some(p) = lib
                    .recordings
                    .iter()
                    .find(|r| r.id == editor.id)
                    .and_then(|r| r.transcript.phrases.get(selected.selected() as usize))
                {
                    editor
                        .media
                        .seek((p.start * 1_000_000.0 / editor.rate.get()).round() as i64);
                    crate::playback::play(&editor.media);
                }
            }
        });
        let handler = self.media.connect_playing_notify({
            let play = play.downgrade();
            move |m| {
                if let Some(b) = play.upgrade() {
                    b.set_label(tr(if m.is_playing() {
                        "Пауза"
                    } else {
                        "С фразы"
                    }));
                }
            }
        });
        selection.connect_selected_notify({
            let media = self.media.clone();
            move |_| media.pause()
        });
        controls.append(&play);
        right.append(&controls);
        let scroll = gtk::ScrolledWindow::builder()
            .child(&list)
            .vexpand(true)
            .has_frame(true)
            .min_content_height(height - 40)
            .hscrollbar_policy(gtk::PolicyType::Never)
            .build();
        right.append(&scroll);
        panels.append(&right);

        let open = Rc::new(Cell::new(None));
        jump.connect_clicked({
            let dialog = d.downgrade();
            let open = open.clone();
            move |_| {
                if let Some(dialog) = dialog.upgrade() {
                    open.set(Some(selection.selected()));
                    dialog.close();
                }
            }
        });
        d.connect_closed({
            let editor = self.clone();
            let handler = RefCell::new(Some(handler));
            move |_| {
                if let Some(h) = handler.take() {
                    editor.media.disconnect(h);
                }
                editor.media.pause();
                if let Some(i) = open.take()
                    && i < editor.model.n_items()
                {
                    editor.selection.set_selected(i);
                    editor.list.scroll_to(i, gtk::ListScrollFlags::NONE, None);
                    editor.play_phrase();
                }
            }
        });
        panels
    }

    fn clear_chat(self: &Rc<Self>, dialog: &adw::Dialog) {
        let confirm = adw::AlertDialog::new(
            Some(tr("Очистить чат этой записи?")),
            Some(tr(
                "Вопросы и ответы удалятся с этого компьютера. Расшифровка и протокол сохранятся.",
            )),
        );
        confirm.add_response("cancel", tr("Отмена"));
        confirm.set_close_response("cancel");
        confirm.add_response("clear", tr("Очистить чат"));
        confirm.set_response_appearance("clear", adw::ResponseAppearance::Destructive);
        let expected = self.record().chat;
        let editor = self.clone();
        let sheet = dialog.downgrade();
        confirm.connect_response(Some("clear"), move |_, _| {
            let Some(owner) = editor.owner.upgrade() else {
                return;
            };
            let id = editor.id;
            if owner.assistant_status(id, true).0 {
                return;
            }
            let expected = expected.clone();
            let done = editor.clone();
            let sheet = sheet.clone();
            editor.state.commit(
                move |lib| {
                    let r = lib
                        .recordings
                        .iter_mut()
                        .find(|r| r.id == id)
                        .ok_or("Запись больше недоступна.")?;
                    if r.chat != expected {
                        return Err("Чат изменился. Откройте его снова.".into());
                    }
                    r.chat = None;
                    Ok(())
                },
                move |result| match result {
                    Ok(()) => {
                        owner.mark_read(id, true);
                        if let Some(d) = sheet.upgrade() {
                            d.close();
                        }
                    }
                    Err(e) => show_error(&done.root, tr(&e)),
                },
            );
        });
        confirm.present(self.root.root().as_ref());
    }

    pub(super) fn assistant(self: &Rc<Self>, chat: bool) {
        let Some(owner) = self.owner.upgrade() else {
            return;
        };
        if owner.assistant_status(self.id, chat).0 {
            owner.show_assistant_progress(self.id, chat, &self.root);
            return;
        }
        if !self.ready_to_leave() {
            return;
        }
        let issue = owner.assistant_problem(self.id, chat);
        owner.mark_read(self.id, chat);
        let record = self.record();
        let (history, links) = assistant_history(&record, chat);
        let compare = !history.is_empty();
        let has_text = !record.transcript.phrases.is_empty();
        if !compare && !has_text {
            show_error(&self.root, tr("Сначала расшифруйте запись."));
            return;
        }
        self.media.pause();
        let title = tr(if chat {
            "Чат по записи"
        } else {
            "Протокол встречи"
        });
        let d = adw::Dialog::builder()
            .title(title)
            .content_width(if compare { 952 } else { 514 })
            .content_height(if compare {
                624
            } else if chat {
                380
            } else {
                328
            })
            .build();
        let toolbar = adw::ToolbarView::new();
        let header = adw::HeaderBar::new();
        let review = gtk::Button::with_label(tr("Проверить текст"));
        review.add_css_class("suggested-action");
        review.set_sensitive(has_text);
        header.pack_end(&review);
        toolbar.add_top_bar(&header);
        let panel = gtk::Box::new(gtk::Orientation::Vertical, 10);
        panel.set_margin_top(12);
        panel.set_margin_bottom(18);
        panel.set_margin_start(18);
        panel.set_margin_end(18);
        if compare {
            let jump = gtk::Button::with_label(tr("К реплике"));
            jump.set_sensitive(has_text);
            header.pack_start(&jump);
            if chat {
                let clear = gtk::Button::with_label(tr("Очистить…"));
                let editor = self.clone();
                let sheet = d.downgrade();
                clear.connect_clicked(move |_| {
                    if let Some(d) = sheet.upgrade() {
                        editor.clear_chat(&d);
                    }
                });
                header.pack_start(&clear);
            }
            panel.append(&self.compare_sources(&d, &history, links, &jump));
        }
        let connection = match Connection::new(&self.state, false) {
            Ok(c) => c,
            Err(e) => {
                show_error(&self.root, tr(&e));
                return;
            }
        };
        if let Some(ref problem) = issue {
            let message = gtk::Label::builder()
                .label(tr(problem))
                .wrap(true)
                .xalign(0.)
                .build();
            message.add_css_class("error");
            panel.append(&message);
        }
        let question = gtk::Entry::builder()
            .placeholder_text(tr("Вопрос о записи"))
            .max_length(2000)
            .build();
        if chat {
            if let Some(items) = record.chat.as_ref().filter(|h| !h.is_empty()) {
                let row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
                let answers: Vec<_> = items.iter().rev().map(|m| m.answer.clone()).collect();
                let names: Vec<_> = (1..=answers.len())
                    .rev()
                    .map(|i| format!("{} {i}", tr("Ответ")))
                    .collect();
                let choice = gtk::DropDown::from_strings(
                    &names.iter().map(String::as_str).collect::<Vec<_>>(),
                );
                let copy = gtk::Button::with_label(tr("Скопировать ответ"));
                row.append(&choice);
                row.append(&copy);
                let weak = choice.downgrade();
                copy.connect_clicked(move |b| {
                    if let Some(selected) = weak.upgrade()
                        && let Some(answer) = answers.get(selected.selected() as usize)
                    {
                        b.clipboard().set_text(answer);
                        b.set_label(tr("Скопировано"));
                    }
                });
                choice.connect_selected_notify(move |_| copy.set_label(tr("Скопировать ответ")));
                panel.append(&row);
            } else {
                for sample in [
                    "О чём договорились?",
                    "Кто за что отвечает и какие сроки назвали?",
                    "Что осталось нерешённым?",
                ] {
                    let b = gtk::Button::with_label(tr(sample));
                    b.add_css_class("flat");
                    let entry = question.clone();
                    b.connect_clicked(move |_| {
                        entry.set_text(tr(sample));
                        entry.grab_focus();
                    });
                    panel.append(&b);
                }
            }
            question.connect_changed(|entry| entry.remove_css_class("error"));
            panel.append(&question);
        }
        let mask = gtk::CheckButton::with_label(tr("Заменить подписи спикеров номерами"));
        let state = self.state.clone();
        mask.set_active(crate::preferences::read(&state).masked);
        mask.connect_toggled(move |b| {
            let store = &state.storage;
            if let Ok(mut prefs) = zvuk_core::desktop::preferences(store) {
                prefs.masked = b.is_active();
                if let Err(error) =
                    zvuk_core::desktop::run(store, "configure", json!({"settings":prefs}))
                {
                    show_error(b, &error.to_string());
                }
            }
        });
        if compare {
            let expand = gtk::Expander::new(Some(tr("Настройки отправки")));
            expand.set_child(Some(&connection.panel));
            expand.set_expanded(issue.is_some());
            panel.append(&expand);
        } else {
            panel.append(&connection.panel);
        }
        panel.append(&mask);
        let scroll = gtk::ScrolledWindow::builder()
            .child(&panel)
            .hscrollbar_policy(gtk::PolicyType::Never)
            .build();
        toolbar.set_content(Some(&scroll));
        d.set_child(Some(&toolbar));
        let editor = self.clone();
        let dialog = d.downgrade();
        review.connect_clicked(move |button| {
            if chat && question.text().trim().is_empty() {
                question.grab_focus();
                question.add_css_class("error");
                question.set_placeholder_text(Some(tr("Введите вопрос.")));
                return;
            }
            let Some(dialog) = dialog.upgrade() else { return };
            let (model, effort) = match connection.persist() {
                Ok(settings) => settings,
                Err(e) => {
                    show_error(&connection.panel, tr(&e));
                    return;
                }
            };
            let target = connection.target();
            let model_label = connection.model_label();
            let mut req = json!({
                "action": "preview",
                "id": editor.id,
                "provider": target,
                "masked": mask.is_active(),
                "model": model,
                "effort": effort,
                "english": crate::preferences::english(),
                "question": if chat { question.text().to_string() } else { String::new() }
            });
            let secret = connection.key.text().to_string();
            connection.key.set_text("");
            let save = connection.save.is_active();
            let editor = editor.clone();
            button.set_sensitive(false);
            dialog.close();
            let store = editor.state.storage.clone();
            let input = req.clone();
            glib::spawn_future_local(async move {
                let reply = gio::spawn_blocking(move || crate::tools::invoke(store.root(), input)).await;
                let preview = match reply {
                    Ok(Ok(v)) => v,
                    Ok(Err(e)) => {
                        show_error(&editor.root, tr(&e));
                        return;
                    }
                    Err(_) => {
                        show_error(&editor.root, tr("Проверьте модель и наличие расшифровки."));
                        return;
                    }
                };
                let Some(messages) = preview["messages"].as_array().filter(|v| !v.is_empty()) else {
                    return;
                };
                for (i, message) in messages.iter().enumerate() {
                    let Some(parent) = editor.root.root() else { return };
                    let title = format!("{target} · {model_label} · {}/{}", i + 1, messages.len());
                    let dialog = adw::AlertDialog::new(Some(&title), Some(tr(
                        "Проверьте личные сведения. Запросы будут отправлены после подтверждения всех частей. Медиа останутся на компьютере."
                    )));
                    let text = format!("{}\n\n{}", preview["instruction"].as_str().unwrap_or(""), message.as_str().unwrap_or(""));
                    if text.contains('\0') {
                        show_error(&editor.root, tr("Не удалось показать весь текст. Отправка отменена."));
                        return;
                    }
                    dialog.set_extra_child(Some(&show_text(&text, 280)));
                    dialog.add_response("cancel", tr("Отмена"));
                    dialog.set_close_response("cancel");
                    let send = if i + 1 == messages.len() {
                        format!("{}: {target}", tr("Отправить"))
                    } else {
                        tr("Подтвердить часть").into()
                    };
                    dialog.add_response("send", &send);
                    dialog.set_response_appearance("send", adw::ResponseAppearance::Suggested);
                    if dialog.choose_future(Some(&parent)).await.as_str() != "send" {
                        return;
                    }
                }
                req["action"] = json!("send");
                req["confirmations"] = json!(messages.len());
                req["approved"] = preview;
                if editor.root.root().is_some() && let Some(owner) = editor.owner.upgrade() {
                    owner.start_assistant(editor.id, chat, req, move || credentials(&target, &secret, save));
                }
            });
        });
        d.present(self.root.root().as_ref());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn compare_sources_resolves_current_positions_and_ignores_removed_ids() {
        let mut r = Recording::new("meeting.mp4".into());
        let first = zvuk_core::Phrase::new(1., 2., 0, "Question");
        let second = zvuk_core::Phrase::new(3., 4., 1, "Answer");
        r.minutes = Some(serde_json::from_value(json!({
            "summary":"summary", "decisions":["first"], "tasks":[{"what":"second","who":"A","when":"today"}],
            "notes":[
                {"kind":"decision","index":0,"explanation":"","phraseIDs":[second.id,Uuid::new_v4(),second.id]},
                {"kind":"task","index":0,"explanation":"","phraseIDs":[second.id,first.id]},
                {"kind":"task","index":7,"explanation":"","phraseIDs":[first.id]}
            ]
        })).unwrap());
        r.transcript.phrases = vec![first, second];
        let (history, links) = assistant_history(&r, false);
        assert!(history.contains("second  A  today"));
        assert_eq!(links.iter().map(|(_, i)| *i).collect::<Vec<_>>(), [1, 1, 0]);
        assert_ne!(links[0].0, links[1].0);
        r.transcript.phrases.remove(0);
        let (_, links) = assistant_history(&r, false);
        assert_eq!(links.iter().map(|(_, i)| *i).collect::<Vec<_>>(), [0, 0]);
    }
}
