use super::*;
use zvuk_core::Transcript;

fn viewport(target: f64, upper: f64, page: f64) -> f64 {
    (target - page / 2.).clamp(0., (upper - page).max(0.))
}

impl Editor {
    pub(super) fn setup_overview(
        self: &Rc<Self>,
        scroll: &gtk::ScrolledWindow,
        zoom_out: &gtk::Button,
        zoom_in: &gtk::Button,
    ) {
        let tools = &self.timeline_tools;
        let line = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        line.set_margin_start(8);
        line.set_margin_end(8);
        let tracks = gtk::ToggleButton::with_label(tr("Дорожки"));
        tracks.add_css_class("flat");
        tracks.set_tooltip_text(Some(tr("Показать дорожки и изменить имена спикеров")));
        line.append(&tracks);
        let area = &tools.overview;
        area.set_cursor_from_name(Some("grab"));
        area.set_tooltip_text(Some(tr(
            "Перетащите рамку для прокрутки. Колесо меняет масштаб.",
        )));
        let adj = scroll.hadjustment();
        let frame = adj.clone();
        let weak = Rc::downgrade(self);
        area.set_draw_func(move |_, cr, w, h| {
            let Some(editor) = weak.upgrade() else { return };
            let lib = editor.state.library.borrow();
            let Some(r) = lib.recordings.iter().find(|r| r.id == editor.id) else {
                return;
            };
            let Some(m) = r.media.as_ref().filter(|m| m.duration > 0.) else {
                return;
            };
            let w = w as f64;
            let h = h as f64;
            let px = w / m.duration;
            cr.set_source_rgba(0.33, 0.52, 0.81, 0.12);
            let _ = cr.paint();
            cr.set_source_rgba(0.27, 0.47, 0.83, 0.75);
            for p in &r.transcript.phrases {
                cr.rectangle(
                    p.start * px,
                    h * 0.25,
                    ((p.end - p.start) * px).max(1.),
                    h * 0.5,
                );
            }
            let _ = cr.fill();
            let scale = w / frame.upper().max(1.);
            let left = frame.value() * scale;
            let width = frame.page_size() * scale;
            cr.rectangle(left + 1., 1., (width - 2.).max(1.), (h - 2.).max(1.));
            cr.set_source_rgba(0.07, 0.39, 0.82, 0.12);
            let _ = cr.fill_preserve();
            cr.set_source_rgb(0.12, 0.37, 0.8);
            cr.set_line_width(2.);
            let _ = cr.stroke();
            let at = editor.media.timestamp().max(0) as f64 / 1e6 * editor.rate.get() * px;
            cr.rectangle(at, 0., 2., h);
            cr.set_source_rgb(0.9, 0.27, 0.18);
            let _ = cr.fill();
        });
        let weak = area.downgrade();
        let draw = move || {
            if let Some(area) = weak.upgrade() {
                area.queue_draw()
            }
        };
        let render = draw.clone();
        adj.connect_changed(move |_| render());
        let render = draw.clone();
        adj.connect_value_changed(move |_| render());
        self.media.connect_timestamp_notify(move |_| draw());
        let drag = gtk::GestureDrag::new();
        let origin = Rc::new(Cell::new(0.));
        let hold = origin.clone();
        let frame = adj.clone();
        drag.connect_drag_begin(move |gesture, x, _| {
            let Some(w) = gesture.widget() else { return };
            let target = x * frame.upper() / w.width().max(1) as f64;
            if !(frame.value()..=frame.value() + frame.page_size()).contains(&target) {
                frame.set_value(viewport(target, frame.upper(), frame.page_size()));
            }
            hold.set(frame.value());
            w.set_cursor_from_name(Some("grabbing"));
        });
        drag.connect_drag_update(move |gesture, dx, _| {
            if let Some(w) = gesture.widget() {
                adj.set_value(origin.get() + dx * adj.upper() / w.width().max(1) as f64);
            }
        });
        drag.connect_drag_end(|gesture, _, _| {
            if let Some(w) = gesture.widget() {
                w.set_cursor_from_name(Some("grab"))
            }
        });
        area.add_controller(drag);
        let scale = gtk::EventControllerScroll::new(
            gtk::EventControllerScrollFlags::VERTICAL | gtk::EventControllerScrollFlags::DISCRETE,
        );
        let decrease = zoom_out.downgrade();
        let increase = zoom_in.downgrade();
        scale.connect_scroll(move |_, _, dy| {
            if let Some(btn) = if dy > 0. {
                decrease.upgrade()
            } else {
                increase.upgrade()
            } {
                btn.emit_clicked();
            }
            glib::Propagation::Stop
        });
        area.add_controller(scale);
        line.append(area);
        let pane = gtk::ScrolledWindow::builder()
            .child(&tools.tracks)
            .propagate_natural_height(true)
            .max_content_height(116)
            .visible(false)
            .hscrollbar_policy(gtk::PolicyType::Never)
            .build();
        self.root.append(&pane);
        tracks.connect_toggled(move |b| pane.set_visible(b.is_active()));
        self.root.append(&line);
    }

    pub(in crate::editor) fn update_overview(&self, r: &Recording) {
        let tools = &self.timeline_tools;
        tools.overview.queue_draw();
        let tracks = &tools.tracks;
        while let Some(child) = tracks.first_child() {
            tracks.remove(&child);
        }
        let transcript = &r.transcript;
        let duration = r.media.as_ref().map_or(0., |m| m.duration).max(0.01);
        let count = transcript
            .names
            .len()
            .max(usize::from(!transcript.phrases.is_empty()))
            .min(256);
        let mut groups = vec![Vec::new(); count];
        for (i, p) in transcript.phrases.iter().enumerate() {
            if let Some(parts) = groups.get_mut(p.speaker as usize) {
                parts.push((i, p.start, p.end));
            }
        }
        for (index, parts) in groups
            .into_iter()
            .enumerate()
            .filter(|(_, p)| !p.is_empty())
        {
            let line = gtk::Box::new(gtk::Orientation::Horizontal, 8);
            line.set_margin_start(8);
            line.set_margin_end(8);
            let name = transcript.label(index as i32, false, english());
            let edit = gtk::Entry::builder()
                .text(&name)
                .width_chars(12)
                .max_width_chars(16)
                .secondary_icon_name("document-save-symbolic")
                .tooltip_text(tr("Измените имя спикера и нажмите Enter"))
                .build();
            let launch = self.timeline_tools.rename_track.clone();
            let old = name.clone();
            edit.connect_activate(move |input| {
                let new = input.text().trim().to_owned();
                if new == old {
                    return;
                }
                if new.is_empty() {
                    input.set_text(&old);
                    return;
                }
                if let Some(editor) = launch.borrow().upgrade() {
                    if editor.ready_to_leave() {
                        editor.rename_track(index, &old, new);
                    } else {
                        input.set_text(&old);
                    }
                }
            });
            edit.connect_icon_release(|entry, _| entry.emit_activate());
            line.append(&edit);
            let area = gtk::DrawingArea::builder()
                .content_height(25)
                .hexpand(true)
                .build();
            let parts = Rc::new(parts);
            let draw = parts.clone();
            area.set_draw_func(move |_, cr, w, h| {
                let shade = [
                    (0.16, 0.45, 0.9),
                    (0.04, 0.62, 0.5),
                    (0.64, 0.3, 0.82),
                    (0.88, 0.5, 0.14),
                ][index % 4];
                cr.set_source_rgba(shade.0, shade.1, shade.2, 0.15);
                let _ = cr.paint();
                cr.set_source_rgba(shade.0, shade.1, shade.2, 0.8);
                let px = w as f64 / duration;
                for (_, a, b) in draw.iter() {
                    cr.rectangle(a * px, 4., ((b - a) * px).max(1.), h as f64 - 8.);
                }
                let _ = cr.fill();
            });
            let tap = gtk::GestureClick::new();
            let weak = self.timeline_tools.rename_track.clone();
            tap.connect_pressed(move |g, _, x, _| {
                let Some(e) = weak.borrow().upgrade() else {
                    return;
                };
                let Some(area) = g.widget() else { return };
                let at = x * duration / area.width().max(1) as f64;
                if let Some((i, _, _)) = parts.iter().find(|(_, a, b)| *a <= at && at < *b)
                    && e.ready_to_leave()
                {
                    e.selection.set_selected(*i as u32);
                    e.list
                        .scroll_to(*i as u32, gtk::ListScrollFlags::NONE, None);
                    e.play_phrase();
                }
            });
            area.add_controller(tap);
            area.set_cursor_from_name(Some("pointer"));
            line.append(&area);
            tracks.append(&line);
        }
    }

    fn rename_track(self: &Rc<Self>, index: usize, old: &str, new: String) {
        let mut transcript = self.record().transcript;
        if transcript.label(index as i32, false, english()) != old
            || !rename(&mut transcript, index, &new)
        {
            show_error(&self.root, tr("Выберите уникальное имя спикера."));
            return;
        }
        self.persist(
            Action::Edit,
            Change::Voices {
                count: None,
                speakers: transcript
                    .phrases
                    .iter()
                    .map(|p| (p.id, p.speaker))
                    .collect(),
                manual: None,
                names: transcript.names,
                diarize: true,
                stale: true,
            },
        );
    }
}

fn rename(text: &mut Transcript, index: usize, new: &str) -> bool {
    let Ok(key) = zvuk_core::studio::voice_name_key(new) else {
        return false;
    };
    if index > text.names.len()
        || text.names.iter().enumerate().any(|(n, name)| {
            n != index && zvuk_core::studio::voice_name_key(name).is_ok_and(|other| other == key)
        })
    {
        return false;
    }
    if index == text.names.len() {
        text.names.push(new.into())
    } else {
        text.names[index] = new.into();
    }
    true
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn overview_clamps_and_preserves_track_names() {
        assert_eq!(viewport(-1., 720., 180.), 0.);
        assert_eq!(viewport(300., 720., 180.), 210.);
        assert_eq!(viewport(780., 720., 180.), 540.);
        let mut text = Transcript {
            names: vec!["Анна".into(), "Павел".into()],
            ..Default::default()
        };
        assert!(!rename(&mut text, 0, "павел"));
        assert!(rename(&mut text, 0, "Мария"));
        assert_eq!(text.names, ["Мария", "Павел"]);
        assert!(rename(&mut text, 0, &"е\u{301}".repeat(100)));
        assert!(!rename(&mut text, 0, &"е\u{301}".repeat(101)));
        assert_eq!(text.names[0], "е\u{301}".repeat(100));
        assert!(rename(&mut text, 1, "Йона"));
        assert!(!rename(&mut text, 0, "и\u{306}она"));
    }
}
