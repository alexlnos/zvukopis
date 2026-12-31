use super::*;
use std::collections::{BTreeMap, BTreeSet};
use zvuk_core::{Transcript, speakers::SpeakerPlan};

#[derive(Clone)]
pub(super) struct ReviewLine {
    pub index: usize,
    pub label: String,
    pub text: String,
    pub start: f64,
    pub end: f64,
    pub selected: Cell<bool>,
}
impl ReviewLine {
    pub fn new(index: usize, p: &zvuk_core::Phrase, detail: &str) -> Self {
        let time = zvuk_core::export::clock(p.start, false);
        Self {
            index,
            start: p.start,
            end: p.end,
            label: format!("{time}  ·  {detail}"),
            text: p.text.clone(),
            selected: Cell::new(true),
        }
    }
}

fn current(item: &gtk::ListItem) -> Option<glib::BoxedAnyObject> {
    item.item().and_downcast::<glib::BoxedAnyObject>()
}

impl Editor {
    // ListView virtualises the proposal so long meetings don't allocate a widget for every phrase.
    pub(super) fn review_lines(
        self: &Rc<Self>,
        heading: &str,
        information: &str,
        rows: Vec<ReviewLine>,
        extra: Option<&gtk::Widget>,
        submit: &str,
        apply: impl Fn(&Rc<Self>, Vec<usize>) + 'static,
    ) {
        if rows.is_empty() {
            show_error(&self.root, tr("Подходящих реплик нет."));
            return;
        }
        self.media.pause();
        let d = adw::Dialog::builder()
            .title(tr(heading))
            .content_width(710)
            .content_height(570)
            .build();
        let view = adw::ToolbarView::new();
        let header = adw::HeaderBar::new();
        let ok = gtk::Button::with_label(tr(submit));
        ok.add_css_class("suggested-action");
        header.pack_end(&ok);
        view.add_top_bar(&header);
        let box_ = gtk::Box::new(gtk::Orientation::Vertical, 10);
        box_.set_margin_start(16);
        box_.set_margin_end(16);
        box_.set_margin_bottom(16);
        let info = gtk::Label::new(Some(tr(information)));
        info.set_xalign(0.);
        info.set_wrap(true);
        box_.append(&info);
        if let Some(extra) = extra {
            box_.append(extra);
        }
        let tools = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let all = gtk::Button::with_label(tr("Выбрать все"));
        let clear = gtk::Button::with_label(tr("Снять все"));
        let counter = gtk::Label::new(None);
        counter.set_hexpand(true);
        counter.set_xalign(1.);
        counter.add_css_class("secondary");
        let media = playback::stream();
        media.set_filename(self.state.storage.copy(&self.record()));
        let stop = playback::icon("media-playback-stop-symbolic", "Остановить");
        let clip = media.clone();
        stop.connect_clicked(move |_| clip.pause());
        let until = Rc::new(Cell::new(0i64));
        let limit = until.clone();
        media.connect_timestamp_notify(move |m| {
            if m.is_playing() && !m.is_seeking() && limit.get() > 0 && m.timestamp() >= limit.get()
            {
                m.pause();
                limit.set(0);
            }
        });
        tools.append(&all);
        tools.append(&clear);
        tools.append(&counter);
        tools.append(&stop);
        box_.append(&tools);
        let store = gio::ListStore::new::<glib::BoxedAnyObject>();
        let count = rows.len();
        let selected = Rc::new(Cell::new(rows.iter().filter(|r| r.selected.get()).count()));
        let button = ok.downgrade();
        let count_selected = selected.clone();
        let update = Rc::new(move || {
            let n = count_selected.get();
            counter.set_text(&format!("{}  {n} / {count}", tr("Выбрано")));
            if let Some(button) = button.upgrade() {
                button.set_sensitive(n > 0);
            }
        });
        update();
        store.extend_from_slice(
            &rows
                .into_iter()
                .map(glib::BoxedAnyObject::new)
                .collect::<Vec<_>>(),
        );
        for (button, value) in [(all, true), (clear, false)] {
            let store = store.clone();
            let selected = selected.clone();
            let update = update.clone();
            button.connect_clicked(move |_| {
                // GtkListView skips rebinding rows when an items-changed
                // notification refers to the same object identities.
                let rows = store
                    .iter::<glib::BoxedAnyObject>()
                    .flatten()
                    .map(|obj| {
                        let row = obj.borrow::<ReviewLine>().clone();
                        row.selected.set(value);
                        glib::BoxedAnyObject::new(row)
                    })
                    .collect::<Vec<_>>();
                selected.set(if value { count } else { 0 });
                update();
                store.splice(0, store.n_items(), &rows);
            });
        }
        let factory = gtk::SignalListItemFactory::new();
        let stream = media.clone();
        factory.connect_setup(move |_, obj| {
            let item = obj.downcast_ref::<gtk::ListItem>().unwrap();
            let line = gtk::Box::new(gtk::Orientation::Horizontal, 8);
            line.set_margin_top(7);
            line.set_margin_bottom(7);
            let choice = gtk::CheckButton::new();
            let block = gtk::Box::new(gtk::Orientation::Vertical, 4);
            block.set_hexpand(true);
            let detail = gtk::Label::new(None);
            detail.add_css_class("accent");
            detail.set_xalign(0.);
            detail.set_ellipsize(gtk::pango::EllipsizeMode::End);
            let text = gtk::Label::new(None);
            text.set_xalign(0.);
            text.set_wrap(true);
            text.set_lines(3);
            text.set_ellipsize(gtk::pango::EllipsizeMode::End);
            block.append(&detail);
            block.append(&text);
            choice.set_child(Some(&block));
            choice.set_hexpand(true);
            let weak = item.downgrade();
            let selected = selected.clone();
            let update = update.clone();
            choice.connect_toggled(move |c| {
                let Some(obj) = weak.upgrade().as_ref().and_then(current) else {
                    return;
                };
                let row = obj.borrow::<ReviewLine>();
                if row.selected.replace(c.is_active()) != c.is_active() {
                    selected.set(if c.is_active() {
                        selected.get() + 1
                    } else {
                        selected.get().saturating_sub(1)
                    });
                    update();
                }
            });
            let play = playback::icon("media-playback-start-symbolic", "Прослушать реплику");
            let weak = item.downgrade();
            let media = stream.clone();
            let until = until.clone();
            playback::control(&play);
            play.connect_clicked(move |_| {
                let Some(obj) = weak.upgrade().as_ref().and_then(current) else {
                    return;
                };
                let row = obj.borrow::<ReviewLine>();
                media.pause();
                playback::resume(&media, (row.start * 1e6).round() as i64);
                until.set((row.end * 1e6).round() as i64);
                playback::play(&media);
            });
            line.append(&choice);
            line.append(&play);
            item.set_child(Some(&line));
        });
        factory.connect_bind(|_, obj| {
            let item = obj.downcast_ref::<gtk::ListItem>().unwrap();
            let Some(obj) = current(item) else { return };
            let row = obj.borrow::<ReviewLine>();
            let button = item
                .child()
                .unwrap()
                .first_child()
                .and_downcast::<gtk::CheckButton>()
                .unwrap();
            let block = button.child().unwrap();
            block
                .first_child()
                .and_downcast::<gtk::Label>()
                .unwrap()
                .set_text(&row.label);
            block
                .last_child()
                .and_downcast::<gtk::Label>()
                .unwrap()
                .set_text(&row.text);
            button.set_active(row.selected.get());
            button.set_tooltip_text(Some(&row.text));
        });
        let list = gtk::ListView::new(
            Some(gtk::NoSelection::new(Some(store.clone()))),
            Some(factory),
        );
        box_.append(
            &gtk::ScrolledWindow::builder()
                .child(&list)
                .vexpand(true)
                .hscrollbar_policy(gtk::PolicyType::Never)
                .build(),
        );
        view.set_content(Some(&box_));
        d.set_child(Some(&view));
        let dialog = d.downgrade();
        let weak = Rc::downgrade(self);
        ok.connect_clicked(move |_| {
            let (Some(d), Some(e)) = (dialog.upgrade(), weak.upgrade()) else {
                return;
            };
            let indices = store
                .iter::<glib::BoxedAnyObject>()
                .flatten()
                .filter_map(|obj| {
                    let row = obj.borrow::<ReviewLine>();
                    row.selected.get().then_some(row.index)
                })
                .collect::<Vec<_>>();
            if indices.is_empty() {
                return;
            }
            d.close();
            apply(&e, indices);
        });
        d.connect_closed(move |_| {
            media.pause();
            media.clear();
        });
        d.present(self.root.root().as_ref());
    }

    pub(super) fn analyze(self: &Rc<Self>) {
        if !self.ready_to_leave() {
            return;
        }
        self.media.pause();
        let r = self.record();
        let d = adw::AlertDialog::new(
            Some(tr("Разметить спикеров заново")),
            Some(tr(
                "Перед сохранением можно прослушать реплики и выбрать изменения. Текст и время сохранятся.",
            )),
        );
        let box_ = gtk::Box::new(gtk::Orientation::Vertical, 10);
        let line = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let label = gtk::Label::new(Some(tr("Максимум участников · 0 — автоматически")));
        label.set_hexpand(true);
        label.set_wrap(true);
        label.set_xalign(0.);
        let limit = r.speaker_count.unwrap_or(12).clamp(12, 32);
        let count = gtk::SpinButton::with_range(0., limit as f64, 1.);
        count.set_value(r.speaker_count.unwrap_or_default() as f64);
        line.append(&label);
        line.append(&count);
        box_.append(&line);
        let keep = gtk::CheckButton::with_label(tr("Сохранить назначенных вручную спикеров"));
        keep.set_active(true);
        keep.set_visible(
            r.transcript
                .phrases
                .iter()
                .any(|p| p.manual_speaker == Some(true)),
        );
        box_.append(&keep);
        d.set_extra_child(Some(&box_));
        d.add_response("cancel", tr("Отмена"));
        d.set_close_response("cancel");
        d.add_response("analyze", tr("Проверить"));
        d.set_response_appearance("analyze", adw::ResponseAppearance::Suggested);
        let weak = Rc::downgrade(self);
        d.connect_response(Some("analyze"), move |_, _| {
            if let Some(e) = weak.upgrade() {
                e.analyze_with(count.value_as_int(), keep.is_active());
            }
        });
        d.present(self.root.root().as_ref());
    }

    fn analyze_with(self: &Rc<Self>, count: i32, keep: bool) {
        let r = self.record();
        let duration = r.media.as_ref().map(|m| m.duration);
        let before = r.transcript;
        if count == 1 {
            let plan = SpeakerPlan {
                names: vec![String::new()],
                speakers: vec![0; before.phrases.len()],
            };
            self.review_analysis(before, plan, count, keep);
            return;
        }
        let weak = Rc::downgrade(self);
        crate::tools::run_job(
            &self.root,
            self.state.storage.root(),
            "Определяем спикеров",
            // Even protected phrases contribute evidence for the old speaker's
            // name. Keep their actual assignments when applying the proposal.
            serde_json::json!({"action":"voices","id":self.id,"speakerCount":count,"keepManual":false}),
            duration,
            move |reply| {
                let Some(e) = weak.upgrade() else { return };
                match reply.and_then(|v| {
                    serde_json::from_value(v).map_err(|_| "Ошибка анализа.".to_string())
                }) {
                    Ok(plan) => e.review_analysis(before, plan, count, keep),
                    Err(err) if err == zvuk_core::CoreError::SpeakerModelMissing.to_string() => {
                        crate::models::show(&e.state);
                        e.notice.set_text(tr(
                            "Установите «Разделение по спикерам» в разделе «Модели».",
                        ));
                        e.notice.set_visible(true);
                    }
                    Err(err) => show_error(&e.root, tr(&err)),
                }
            },
        );
    }

    fn review_analysis(
        self: &Rc<Self>,
        before: Transcript,
        plan: SpeakerPlan,
        count: i32,
        keep: bool,
    ) {
        if self.record().transcript != before {
            show_error(&self.root, tr("Расшифровка изменилась."));
            return;
        }
        let Some(plan) = resolve_plan(&before, &plan) else {
            show_error(&self.root, tr("Ошибка анализа."));
            return;
        };
        let labels = Transcript {
            names: plan.names.clone(),
            ..Default::default()
        };
        let rows = before
            .phrases
            .iter()
            .enumerate()
            .filter(|(i, _)| proposed_change(&before, &plan, *i, keep))
            .map(|(i, p)| {
                let from = if before.names.is_empty() {
                    tr("Без подписи").to_owned()
                } else {
                    before.label(p.speaker, false, english())
                };
                let target = plan.speakers[i];
                let to = if target as usize >= before.names.len() && !labels.is_unassigned(target) {
                    format!(
                        "{} {}",
                        tr("Новый спикер"),
                        target as usize + 1 - before.names.len()
                    )
                } else {
                    labels.label(target, false, english())
                };
                let mut label = format!("{from}  →  {to}");
                if p.manual_speaker == Some(true) {
                    label.push_str(" · ");
                    label.push_str(tr("Снять защиту назначения"));
                }
                ReviewLine::new(i, p, &label)
            })
            .collect::<Vec<_>>();
        if rows.is_empty() {
            show_error(&self.root, tr("Изменений нет."));
            return;
        }
        self.review_lines("Проверить разметку","Применятся только отмеченные изменения. Перед выбором можно воспроизвести каждую реплику.",
            rows,None,"Применить",move|editor,selected|{
                if editor.record().transcript!=before{show_error(&editor.root,tr("Расшифровка изменилась."));return}
                if let Some(change)=selected_plan(&before,&plan,count,keep,&selected.into_iter().collect()){
                    editor.persist(Action::Edit,change);
                }else{show_error(&editor.root,tr("Ошибка анализа."));}
            });
    }
}

// Model cluster numbers belong to this run only. A previous speaker can
// claim one cluster on a 60% majority of labelled speech, measured in seconds.
// Resolve once for the full recording, independent of the checkboxes.
fn resolve_plan(text: &Transcript, detected: &SpeakerPlan) -> Option<SpeakerPlan> {
    if text.phrases.len() != detected.speakers.len() {
        return None;
    }
    let mut support = vec![BTreeMap::<i32, f64>::new(); detected.names.len()];
    for (phrase, &voice) in text.phrases.iter().zip(&detected.speakers) {
        let duration = phrase.end - phrase.start;
        if !duration.is_finite() || duration <= 0. || phrase.start < 0. {
            return None;
        }
        if detected.names.get(voice as usize)? != zvuk_core::UNASSIGNED
            && !text.names.is_empty()
            && text.names.get(phrase.speaker as usize)? != zvuk_core::UNASSIGNED
        {
            *support[voice as usize].entry(phrase.speaker).or_default() += duration;
        }
    }
    let mut claims = Vec::new();
    for (voice, scores) in support.into_iter().enumerate() {
        let total = scores.values().sum::<f64>();
        if let Some((&track, &seconds)) = scores.iter().max_by(|a, b| a.1.total_cmp(b.1))
            && seconds >= total * 0.6
        {
            claims.push((voice, track, seconds));
        }
    }
    claims.sort_by(|a, b| b.2.total_cmp(&a.2));
    let mut mapping = vec![None; detected.names.len()];
    let mut taken = BTreeSet::new();
    for (voice, track, _) in claims {
        if taken.insert(track) {
            mapping[voice] = Some(track);
        }
    }
    let mut names = text.names.clone();
    let mut speakers = Vec::with_capacity(text.phrases.len());
    for &voice in &detected.speakers {
        let index = voice as usize;
        let track = mapping[index].get_or_insert_with(|| {
            let unknown = detected.names[index] == zvuk_core::UNASSIGNED;
            if unknown && let Some(i) = names.iter().position(|n| n == zvuk_core::UNASSIGNED) {
                return i as i32;
            }
            names.push(if unknown {
                zvuk_core::UNASSIGNED.into()
            } else {
                String::new()
            });
            names.len() as i32 - 1
        });
        speakers.push(*track);
    }
    Some(SpeakerPlan { names, speakers })
}

fn proposed_change(text: &Transcript, plan: &SpeakerPlan, i: usize, keep: bool) -> bool {
    let p = &text.phrases[i];
    if p.manual_speaker == Some(true) {
        return !keep;
    }
    text.names.is_empty() || p.speaker != plan.speakers[i]
}

fn selected_plan(
    text: &Transcript,
    plan: &SpeakerPlan,
    count: i32,
    keep: bool,
    selected: &BTreeSet<usize>,
) -> Option<Change> {
    if text.phrases.len() != plan.speakers.len() {
        return None;
    }
    let mut names = plan.names.clone();
    let mut original_without_tracks = None;
    let mut assignments = Vec::with_capacity(text.phrases.len());
    let mut manual = Vec::with_capacity(text.phrases.len());
    let mut used = BTreeSet::new();
    for (i, p) in text.phrases.iter().enumerate() {
        let changed = selected.contains(&i) && proposed_change(text, plan, i, keep);
        let source = if changed {
            plan.speakers[i]
        } else if text.names.is_empty() {
            *original_without_tracks.get_or_insert_with(|| {
                names.push(String::new());
                names.len() as i32 - 1
            })
        } else {
            p.speaker
        };
        used.insert((names.get(source as usize)? == zvuk_core::UNASSIGNED, source));
        assignments.push((p.id, source));
        manual.push(if changed { None } else { p.manual_speaker });
    }
    // Compact after selection, retaining old track order and putting
    // unassigned speech last. Never merge or lose an unselected speaker.
    let mut remap = vec![0; names.len()];
    let mut compact = Vec::with_capacity(used.len());
    for (_, source) in used {
        remap[source as usize] = compact.len() as i32;
        let label = std::mem::take(&mut names[source as usize]);
        compact.push(if label == format!("Спикер {}", source + 1) {
            format!("Спикер {}", compact.len() + 1)
        } else {
            label
        });
    }
    for (_, speaker) in &mut assignments {
        *speaker = remap[*speaker as usize];
    }
    Some(Change::Voices {
        count: Some((count > 0).then_some(count)),
        speakers: assignments,
        manual: Some(manual),
        names: compact,
        diarize: true,
        stale: true,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn example(owners: &[i32]) -> Recording {
        let mut r = Recording::new("/tmp/synthetic.wav".into());
        r.transcript.names = vec!["Анна".into(), "Борис".into()];
        r.transcript.phrases = owners
            .iter()
            .enumerate()
            .map(|(i, &speaker)| {
                let start = i as f64 * 10.;
                zvuk_core::Phrase::new(start, start + 1., speaker, "a")
            })
            .collect();
        r
    }

    #[test]
    fn new_cluster_numbers_preserve_names_and_partial_review_reuses_the_existing_track() {
        let mut r = example(&[0, 0, 0, 0, 1, 1, 1, 1]);
        let before = r.transcript.clone();
        let mut raw = SpeakerPlan {
            names: vec![String::new(); 2],
            speakers: vec![1, 1, 1, 1, 0, 0, 0, 0],
        };
        let stable = resolve_plan(&before, &raw).unwrap();
        assert_eq!(stable.names, before.names);
        assert!((0..8).all(|i| !proposed_change(&before, &stable, i, true)));
        raw.speakers = vec![1, 1, 1, 0, 1, 0, 0, 0];
        let proposal = resolve_plan(&before, &raw).unwrap();
        let changes = (0..8)
            .filter(|&i| proposed_change(&before, &proposal, i, true))
            .collect::<Vec<_>>();
        assert_eq!(changes, [3, 4]);
        let rollback = selected_plan(&before, &proposal, 2, true, &BTreeSet::from([3]))
            .unwrap()
            .apply(&mut r)
            .unwrap();
        assert_eq!(r.transcript.names, ["Анна", "Борис"]);
        assert_eq!(r.transcript.phrases[3].speaker, 1);
        assert_eq!(r.transcript.phrases[4], before.phrases[4]);
        rollback.apply(&mut r).unwrap();
        assert_eq!(r.transcript, before);
    }

    #[test]
    fn duration_majority_is_inclusive_and_only_one_cluster_can_claim_a_name() {
        let mut r = example(&[0, 1, 1, 0, 1]);
        r.transcript.phrases[0].end = 3.;
        r.transcript.phrases[0].manual_speaker = Some(true);
        let mut raw = SpeakerPlan {
            names: vec![String::new(); 3],
            speakers: vec![0, 0, 0, 1, 2],
        };
        let plan = resolve_plan(&r.transcript, &raw).unwrap();
        // Cluster 0 has 3 s / 5 s from Anna, including a protected phrase.
        // Cluster 1's shorter claim on Anna becomes a distinct anonymous voice.
        assert_eq!(plan.speakers, [0, 0, 0, 2, 1]);
        assert_eq!(plan.names, ["Анна", "Борис", ""]);
        r.transcript.phrases[0].end = 2.99;
        let split = resolve_plan(&r.transcript, &raw).unwrap();
        assert_eq!(split.speakers, [2, 2, 2, 0, 1]);
        raw.speakers[1] = -1;
        assert!(resolve_plan(&r.transcript, &raw).is_none());
    }

    #[test]
    fn reviewed_plan_protects_manual_labels_ignores_deselected_lines_and_undoes_count() {
        let mut r = example(&[0, 0, 1, 1]);
        r.transcript.phrases[0].manual_speaker = Some(true);
        r.speaker_count = Some(5);
        let before = r.transcript.clone();
        let plan = resolve_plan(
            &before,
            &SpeakerPlan {
                names: vec![String::new()],
                speakers: vec![0; 4],
            },
        )
        .unwrap();
        let undo = selected_plan(&before, &plan, 1, true, &BTreeSet::from([0, 2]))
            .unwrap()
            .apply(&mut r)
            .unwrap();
        assert_eq!(r.transcript.names, ["Анна", "Борис", ""]);
        assert_eq!(r.transcript.phrases[0], before.phrases[0]);
        assert_eq!(r.transcript.phrases[1].speaker, 0);
        assert_eq!(r.transcript.phrases[2].speaker, 2);
        assert_eq!(r.transcript.phrases[3], before.phrases[3]);
        assert_eq!(r.speaker_count, Some(1));
        undo.apply(&mut r).unwrap();
        assert_eq!(r.transcript, before);
        assert_eq!(r.speaker_count, Some(5));
        selected_plan(&before, &plan, 0, false, &BTreeSet::from([0]))
            .unwrap()
            .apply(&mut r)
            .unwrap();
        assert_eq!(r.transcript.phrases[0].manual_speaker, None);
        assert_eq!(r.speaker_count, None);
    }
}
