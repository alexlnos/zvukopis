use super::review::ReviewLine;
use super::*;
use serde_json::{Value, json};
use std::collections::{BTreeMap, HashMap, VecDeque};
use zvuk_core::Transcript;

pub(crate) fn profiles(state: &Rc<AppState>, host: &impl IsA<gtk::Widget>) {
    let Some(window) = host.root().and_downcast::<gtk::Window>() else {
        return;
    };
    let app = state.clone();
    let root = state.storage.root().to_owned();
    glib::spawn_future_local(async move {
        let result =
            gio::spawn_blocking(move || crate::tools::invoke(&root, json!({"action":"profiles"})))
                .await;
        let items = match result {
            Ok(Ok(items)) => items,
            Ok(Err(err)) => {
                show_error(&window, tr(&err));
                return;
            }
            Err(_) => {
                show_error(&window, tr("Не удалось открыть библиотеку голосов."));
                return;
            }
        };
        let Some(rows) = items.as_array().filter(|v| !v.is_empty()) else {
            show_error(&window, tr("Сохранённых образцов пока нет."));
            return;
        };
        let labels = gtk::StringList::new(&[]);
        for row in rows {
            labels.append(row["name"].as_str().unwrap_or(""));
        }
        let choice = gtk::DropDown::new(Some(labels), None::<gtk::Expression>);
        let field = gtk::Entry::builder()
            .placeholder_text(tr("Новое имя"))
            .build();
        let content = gtk::Box::new(gtk::Orientation::Vertical, 10);
        content.append(&choice);
        content.append(&field);
        let d = adw::AlertDialog::new(Some(tr("Знакомые голоса")), None);
        d.set_extra_child(Some(&content));
        d.add_response("cancel", tr("Закрыть"));
        d.set_close_response("cancel");
        d.add_response("rename", tr("Переименовать"));
        d.add_response("forget", tr("Удалить образец"));
        d.set_response_appearance("forget", adw::ResponseAppearance::Destructive);
        d.set_response_enabled("rename", false);
        let weak = d.downgrade();
        field.connect_changed(move |entry| {
            if let Some(d) = weak.upgrade() {
                d.set_response_enabled("rename", !entry.text().trim().is_empty());
            }
        });
        let parent = window.clone();
        d.connect_response(None, move |_, action| {
            if action == "cancel" {
                return;
            }
            let entry = &items[choice.selected() as usize];
            let id = &entry["id"];
            if action == "rename" {
                if let Err(error) = zvuk_core::studio::voice_name_key(&field.text()) {
                    show_error(&parent, &error.to_string());
                    return;
                }
                save_profile(
                    &app,
                    &parent,
                    json!({"action":"rename","id":id,"name":field.text().trim()}),
                );
                return;
            }
            let name = entry["name"].as_str().unwrap_or("");
            let dialog = adw::AlertDialog::new(
                Some(tr("Удалить образец голоса?")),
                Some(&format!(
                    "«{name}»\n{}",
                    tr("Расшифровки и имена в записях сохранятся.")
                )),
            );
            dialog.add_response("cancel", tr("Отмена"));
            dialog.set_close_response("cancel");
            dialog.add_response("forget", tr("Удалить образец"));
            dialog.set_response_appearance("forget", adw::ResponseAppearance::Destructive);
            let app = app.clone();
            let host = parent.clone();
            let id = id.clone();
            dialog.connect_response(Some("forget"), move |_, _| {
                save_profile(&app, &host, json!({"action":"forget","id":id}))
            });
            dialog.present(Some(&parent));
        });
        d.present(Some(&window));
    });
}

fn save_profile(app: &Rc<AppState>, window: &gtk::Window, request: Value) {
    let editor = app.clone();
    let parent = window.clone();
    let root = app.storage.root().to_owned();
    glib::spawn_future_local(async move {
        match gio::spawn_blocking(move || crate::tools::invoke(&root, request)).await {
            Ok(Ok(_)) => profiles(&editor, &parent),
            Ok(Err(err)) => show_error(&parent, tr(&err)),
            Err(_) => show_error(&parent, tr("Не удалось изменить образец.")),
        }
    });
}

struct Candidate {
    speaker: i32,
    sample: usize,
    name: String,
    score: f64,
}

fn confident(items: &[Value]) -> Option<(String, f64)> {
    let best = items.first()?;
    let score = best["similarity"].as_f64()?;
    let name = best["name"].as_str()?.trim();
    if name.is_empty()
        || score < 0.65
        || items
            .get(1)
            .and_then(|a| a["similarity"].as_f64())
            .is_some_and(|next| score - next < 0.1)
    {
        return None;
    }
    Some((name.into(), score))
}

fn unique(candidates: &mut Vec<Candidate>) {
    let mut counts = HashMap::new();
    for c in candidates.iter() {
        *counts.entry(c.name.to_lowercase()).or_insert(0usize) += 1;
    }
    candidates.retain(|item| counts.get(&item.name.to_lowercase()) == Some(&1));
}

struct Batch {
    before: Transcript,
    queue: VecDeque<(i32, Vec<usize>)>,
    candidates: Vec<Candidate>,
}

impl Editor {
    pub(super) fn compare_all(self: &Rc<Self>) {
        self.voice_examples(None, false);
    }
    pub(super) fn voice(self: &Rc<Self>, enroll: bool) {
        let Some(i) = self.current.get() else { return };
        let speaker = self.record().transcript.phrases[i].speaker;
        self.voice_examples(Some(speaker), enroll);
    }

    fn voice_examples(self: &Rc<Self>, target: Option<i32>, enroll: bool) {
        let text = self.record().transcript;
        let mut rows = Vec::new();
        let mut lengths = HashMap::new();
        for (i, p) in text.phrases.iter().enumerate() {
            if target.is_some_and(|k| k != p.speaker)
                || text.is_unassigned(p.speaker)
                || p.end - p.start < 2.
            {
                continue;
            }
            let seconds = lengths.entry(p.speaker).or_insert(0.);
            let label = text.label(p.speaker, false, english());
            let line = ReviewLine::new(
                i,
                p,
                &format!("{}  ·  {:.1} {}", label, p.end - p.start, tr("с")),
            );
            line.selected.set(*seconds < 60.);
            *seconds += p.end - p.start;
            rows.push(line);
        }
        if rows.is_empty() {
            show_error(
                &self.root,
                tr("Нужна хотя бы одна реплика длиной от двух секунд."),
            );
            return;
        }
        rows.sort_by_key(|line| text.phrases[line.index].speaker);
        let name = gtk::Entry::builder().placeholder_text(tr("Имя")).build();
        if let Some(speaker) = target
            && let Some(value) = text.names.get(speaker as usize)
        {
            name.set_text(value);
        }
        let consent = gtk::CheckButton::with_label(tr(
            "Участник согласен сохранить образец голоса на этом компьютере",
        ));
        let extra = gtk::Box::new(gtk::Orientation::Vertical, 8);
        extra.append(&name);
        extra.append(&consent);
        self.review_lines(if enroll{"Сохранить голос…"}else{"Сравнить голоса"},
            "Отметьте чистые реплики от двух секунд. Для каждого участника используется до минуты речи. Сравнение выполняется на этом компьютере.",
            rows,enroll.then(||extra.upcast_ref()),if enroll{"Сохранить"}else{"Сравнить"},move|editor,selected|{
                if editor.record().transcript!=text{show_error(&editor.root,tr("Расшифровка изменилась."));return}
                if enroll {
                    if !consent.is_active()||name.text().trim().is_empty(){
                        show_error(&editor.root,tr("Укажите имя и подтвердите согласие на сохранение голоса."));return
                    }
                    if let Err(error) = zvuk_core::studio::voice_name_key(&name.text()) {
                        show_error(&editor.root, &error.to_string());
                        return;
                    }
                    let ids:Vec<Uuid>=selected.iter().map(|&i|text.phrases[i].id).collect();
                    let request=json!({"action":"enroll","speaker":target,"phraseIds":ids,"confirmed":true,"name":name.text().trim(),"id":editor.id});
                    let weak=Rc::downgrade(editor);
                    crate::tools::job(&editor.root,editor.state.storage.root(),"Обработка образца",request,move|result|{
                        if let Some(e)=weak.upgrade(){
                            match result{Ok(_)=>show_error(&e.root,tr("Образец сохранён.")),Err(err)=>show_error(&e.root,tr(&err))}
                        }
                    });
                }else{
                    let mut jobs=BTreeMap::new();
                    for index in selected{jobs.entry(text.phrases[index].speaker).or_insert_with(Vec::new).push(index);}
                    editor.compare_next(Batch{before:text.clone(),queue:jobs.into_iter().collect(),candidates:Vec::new()});
                }
            });
    }

    fn compare_next(self: &Rc<Self>, mut batch: Batch) {
        if self.record().transcript != batch.before {
            show_error(&self.root, tr("Расшифровка изменилась."));
            return;
        }
        let Some((speaker, samples)) = batch.queue.pop_front() else {
            self.match_review(batch);
            return;
        };
        let ids: Vec<_> = samples
            .iter()
            .map(|&i| batch.before.phrases[i].id)
            .collect();
        let request = json!({"action":"compare","speaker":speaker,"phraseIds":ids,"confirmed":true,"id":self.id});
        let weak = Rc::downgrade(self);
        crate::tools::job(
            &self.root,
            self.state.storage.root(),
            "Сравнить голоса",
            request,
            move |result| {
                let Some(editor) = weak.upgrade() else { return };
                let reply = match result {
                    Ok(v) => v,
                    Err(err) => {
                        show_error(&editor.root, tr(&err));
                        return;
                    }
                };
                if let Some((name, score)) = reply.as_array().and_then(|a| confident(a)) {
                    batch.candidates.push(Candidate {
                        speaker,
                        sample: samples[0],
                        name,
                        score,
                    });
                }
                editor.compare_next(batch);
            },
        );
    }

    fn match_review(self: &Rc<Self>, mut batch: Batch) {
        unique(&mut batch.candidates);
        if batch.candidates.is_empty() {
            show_error(
                &self.root,
                tr("Уверенных совпадений нет. Проверьте образцы и выбранные фрагменты."),
            );
            return;
        }
        let before = batch.before;
        let rows = batch
            .candidates
            .iter()
            .enumerate()
            .map(|(i, c)| {
                let old = before.label(c.speaker, false, english());
                ReviewLine::new(
                    i,
                    &before.phrases[c.sample],
                    &format!("{}  →  {}  ·  {:.2}", old, c.name, c.score),
                )
            })
            .collect();
        self.review_lines(
            "Сходство с образцами",
            "Проверьте имена и голоса. Изменятся только выбранные имена.",
            rows,
            None,
            "Применить",
            move |e, chosen| {
                if e.record().transcript != before {
                    show_error(&e.root, tr("Расшифровка изменилась."));
                    return;
                }
                let mut names = before.names.clone();
                for index in chosen {
                    let item = &batch.candidates[index];
                    let Some(i) = usize::try_from(item.speaker).ok().filter(|n| *n < 256) else {
                        return;
                    };
                    if names.len() <= i {
                        names.resize(i + 1, String::new());
                    }
                    names[i] = item.name.clone();
                }
                e.persist(
                    Action::Edit,
                    Change::Voices {
                        count: None,
                        manual: None,
                        speakers: before.phrases.iter().map(|p| (p.id, p.speaker)).collect(),
                        names,
                        diarize: true,
                        stale: true,
                    },
                );
            },
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn weak_ambiguous_and_duplicate_profiles_are_not_suggested() {
        let a = json!({"name":"AA","similarity":0.73});
        let b = json!({"name":"BB","similarity":0.67});
        let c = json!({"name":"CC","similarity":0.53});
        assert!(confident(std::slice::from_ref(&c)).is_none());
        assert!(confident(&[a.clone(), b]).is_none());
        assert_eq!(confident(&[a, c]), Some(("AA".into(), 0.73)));
        let mut suggestions = ["Alice", "alice", "Bob"]
            .map(|name| Candidate {
                speaker: 0,
                sample: 0,
                name: name.into(),
                score: 0.8,
            })
            .into_iter()
            .collect::<Vec<_>>();
        unique(&mut suggestions);
        assert_eq!(suggestions.len(), 1);
        assert_eq!(suggestions[0].name, "Bob");
    }
}
