use super::*;
use std::cell::Cell;
mod gesture;
mod overview;
use gesture::{Drag, Preview, Span};
use std::collections::BTreeSet;

pub(super) struct Tools {
    drag: Cell<Option<Drag>>,
    span: Cell<Option<Span>>,
    marks: RefCell<BTreeSet<usize>>,
    rename_track: RefCell<std::rc::Weak<Editor>>,
    edge: Cell<Option<(Uuid, bool)>>,
    pending_edge: Cell<Option<(Uuid, bool)>>,
    fill: gtk::Button,
    overview: gtk::DrawingArea,
    tracks: gtk::Box,
    merge: gtk::Button,
    clear: gtk::Button,
}

impl Tools {
    pub(super) fn new() -> Self {
        let merge = gtk::Button::new();
        merge.add_css_class("suggested-action");
        let clear = playback::icon("window-close-symbolic", "Снять выделение");
        let fill = gtk::Button::with_label(tr("Заполнить пропуски"));
        for button in [&merge, &clear, &fill] {
            button.set_visible(false);
            button.set_valign(gtk::Align::Center);
        }
        Self {
            drag: Cell::new(None),
            span: Cell::new(None),
            marks: RefCell::default(),
            rename_track: RefCell::default(),
            edge: Cell::new(None),
            pending_edge: Cell::new(None),
            fill,
            overview: gtk::DrawingArea::builder()
                .hexpand(true)
                .content_height(24)
                .build(),
            tracks: gtk::Box::new(gtk::Orientation::Vertical, 2),
            merge,
            clear,
        }
    }

    pub(super) fn dragging(&self) -> bool {
        self.drag.get().is_some()
    }

    fn set_span(&self, span: Option<Span>) {
        self.edge.set(None);
        self.marks.borrow_mut().clear();
        self.fill.set_visible(false);
        self.span.set(span);
        if let Some(s) = span {
            self.merge
                .set_label(&format!("{} ({})", tr("Объединить"), s.range().len()));
        }
        self.merge.set_visible(span.is_some());
        self.clear.set_visible(span.is_some());
    }
}

impl Editor {
    pub(super) fn setup_timeline(self: &Rc<Self>) {
        let row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        row.add_css_class("timeline");
        let out = playback::icon("zoom-out-symbolic", "Уменьшить масштаб");
        let zoom = playback::icon("zoom-in-symbolic", "Увеличить масштаб");
        let scale = Rc::new(Cell::new(1u32));
        let scroll = gtk::ScrolledWindow::builder()
            .child(&self.timeline)
            .hexpand(true)
            .vscrollbar_policy(gtk::PolicyType::Never)
            .min_content_width(180)
            .build();
        let speed = playback::speed_menu(&self.media, &self.state, self.id, self.rate.clone());
        for button in [&out, &zoom] {
            button.set_valign(gtk::Align::Center);
        }
        speed.set_valign(gtk::Align::Center);
        row.append(&out);
        row.append(&scroll);
        row.append(&zoom);
        self.timeline_tools
            .rename_track
            .replace(Rc::downgrade(self));
        self.setup_overview(&scroll, &out, &zoom);
        row.append(&self.timeline_tools.fill);
        row.append(&self.timeline_tools.merge);
        row.append(&self.timeline_tools.clear);
        row.append(&speed);
        self.root.append(&row);
        for (btn, larger) in [(&zoom, true), (&out, false)] {
            let scale = scale.clone();
            let scroll = scroll.clone();
            let area = self.timeline.clone();
            btn.connect_clicked(move |_| {
                let old = scale.get();
                let factor = if larger {
                    (old * 2).min(64)
                } else {
                    (old / 2).max(1)
                };
                scale.set(factor);
                area.set_content_width(if factor == 1 {
                    0
                } else {
                    scroll.width() * factor as i32
                });
                let adj = scroll.hadjustment();
                let center = (adj.value() + adj.page_size() / 2.) / adj.upper().max(1.);
                glib::idle_add_local_once(move || {
                    adj.set_value((center * adj.upper() - adj.page_size() / 2.).max(0.))
                });
            });
        }
        let weak = Rc::downgrade(self);
        let peaks = Rc::new(RefCell::new(Vec::<u8>::new()));
        let data = peaks.clone();
        let path = self.state.storage.wave(self.id);
        let chart = self.timeline.downgrade();
        glib::spawn_future_local(async move {
            let Ok(Ok(raw)) = gio::spawn_blocking(move || {
                use std::io::Read;
                let mut b = Vec::new();
                std::fs::File::open(path)?
                    .take(16_000_000)
                    .read_to_end(&mut b)?;
                Ok::<_, std::io::Error>(b)
            })
            .await
            else {
                return;
            };
            data.replace(raw);
            if let Some(chart) = chart.upgrade() {
                chart.queue_draw();
            }
        });
        self.timeline.set_draw_func(move |_, cr, width, height| {
            let Some(e) = weak.upgrade() else { return };
            let lib = e.state.library.borrow();
            let Some(r) = lib.recordings.iter().find(|r| r.id == e.id) else {
                return;
            };
            let Some(info) = &r.media else { return };
            let w = f64::from(width);
            let h = f64::from(height);
            if width <= 0 || !info.duration.is_finite() || info.duration <= 0. {
                return;
            }
            let px = w / info.duration;
            let (l, _, right, _) = cr.clip_extents().unwrap_or((0., 0., w, h));
            let preview = e
                .timeline_tools
                .drag
                .get()
                .map(|drag| drag.preview(&r.transcript));
            let marked = match preview {
                Some(Preview::Select(span)) => Some(span.range()),
                Some(_) => None,
                None => e.timeline_tools.span.get().map(Span::range),
            };
            let mut grips = None;
            let points = e.timeline_tools.marks.borrow();
            let i = r
                .transcript
                .phrases
                .partition_point(|p| p.end * px < l)
                .saturating_sub(1);
            for (offset, phrase) in r.transcript.phrases[i..].iter().enumerate() {
                let index = i + offset;
                let (mut start, mut end) = (phrase.start, phrase.end);
                if let Some(Preview::Move {
                    index: edge,
                    start: left,
                    time,
                }) = preview
                    && edge == index
                {
                    if left {
                        start = time;
                    } else {
                        end = time;
                    }
                }
                if start * px > right {
                    break;
                }
                let selected = points.contains(&index)
                    || marked.as_ref().is_some_and(|range| range.contains(&index));
                let active =
                    points.is_empty() && marked.is_none() && e.current.get() == Some(index);
                let colors = [
                    (0.18, 0.45, 0.92),
                    (0.04, 0.63, 0.5),
                    (0.63, 0.34, 0.89),
                    (0.85, 0.42, 0.06),
                ];
                let (red, g, b) = colors[(phrase.speaker as usize) % colors.len()];
                let x = start * px;
                let span = ((end - start) * px - 1.).max(1.);
                cr.set_source_rgba(
                    red,
                    g,
                    b,
                    if selected {
                        0.42
                    } else if active {
                        0.30
                    } else {
                        0.16
                    },
                );
                cr.rectangle(x, 2., span, h - 4.);
                let _ = cr.fill();
                cr.set_source_rgb(red, g, b);
                cr.rectangle(x, 2., 1.5, h - 4.);
                let _ = cr.fill();
                if selected || active {
                    cr.set_source_rgb(0.13, 0.43, 0.9);
                    cr.set_line_width(2.);
                    cr.rectangle(x + 1., 3., (span - 2.).max(1.), h - 6.);
                    let _ = cr.stroke();
                }
                if active {
                    grips = Some((x, end * px, phrase.id));
                }
                if span > 54. {
                    let ink = e.timeline.color();
                    cr.set_source_rgba(
                        ink.red().into(),
                        ink.green().into(),
                        ink.blue().into(),
                        0.94,
                    );
                    cr.move_to(x + 5., h - 6.);
                    let _ = cr.show_text(&zvuk_core::export::clock(start, false));
                }
            }
            let data = peaks.borrow();
            cr.set_source_rgba(0.19, 0.48, 0.86, 0.86);
            cr.set_line_width(1.5);
            for x in (l.max(0.) as usize..right.min(w) as usize).step_by(3) {
                let a = (x * data.len() / width as usize).min(data.len());
                let b = ((x + 3) * data.len() / width as usize)
                    .max(a + 1)
                    .min(data.len());
                let peak = f64::from(data[a..b].iter().copied().max().unwrap_or(0)) / 255. * 18.;
                cr.move_to(x as f64, 24. - peak);
                cr.line_to(x as f64, 25. + peak);
            }
            let _ = cr.stroke();
            let x = e.media.timestamp() as f64 / 1e6 * e.rate.get() * px;
            cr.set_source_rgb(0.9, 0.27, 0.18);
            cr.rectangle(x, 0., 2., h);
            let _ = cr.fill();
            if let Some((a, b, id)) = grips {
                for edge in [a, b] {
                    let x = edge.clamp(4., w.max(8.) - 4.);
                    if e.timeline_tools.edge.get() == Some((id, edge == a)) {
                        cr.set_source_rgb(0.95, 0.45, 0.09);
                    } else {
                        cr.set_source_rgb(0.13, 0.36, 0.80);
                    }
                    cr.rectangle(x - 3.5, 2., 7., h - 4.);
                    let _ = cr.fill();
                    cr.set_source_rgb(1., 1., 1.);
                    cr.rectangle(x - 0.75, h / 2. - 7., 1.5, 14.);
                    let _ = cr.fill();
                }
            }
            if let Some(Preview::Move { time, .. }) = preview {
                let label = zvuk_core::export::clock(time, true);
                cr.set_font_size(12.);
                let width = cr.text_extents(&label).map_or(96., |m| m.width() + 14.);
                let x = (time * px - width / 2.).clamp(l, (right - width).max(l));
                cr.set_source_rgb(0.10, 0.25, 0.56);
                cr.rectangle(x, 0., width, 22.);
                let _ = cr.fill();
                cr.set_source_rgb(1., 1., 1.);
                cr.move_to(x + 7., 16.);
                let _ = cr.show_text(&label);
            }
        });
        let weak = Rc::downgrade(self);
        let adj = scroll.hadjustment();
        self.media.connect_timestamp_notify(move |m| {
            if let Some(e) = weak.upgrade() {
                e.timeline.queue_draw();
                if e.follow.is_active() && !e.timeline_tools.dragging() && m.duration() > 0 {
                    let x = m.timestamp() as f64 / m.duration() as f64 * adj.upper();
                    if x < adj.value() || x > adj.value() + adj.page_size() {
                        adj.set_value((x - adj.page_size() * 0.2).max(0.));
                    }
                }
            }
        });
        self.timeline_gestures();
    }

    pub(super) fn clear_timeline_selection(&self) -> bool {
        let tools = &self.timeline_tools;
        if tools.drag.take().is_none()
            && tools.span.get().is_none()
            && tools.marks.borrow().is_empty()
            && tools.edge.get().is_none()
        {
            return false;
        }
        tools.set_span(None);
        self.timeline.queue_draw();
        true
    }

    fn timeline_drag(&self, x: f64, extend: bool) -> Option<Drag> {
        let lib = self.state.library.borrow();
        let r = lib.recordings.iter().find(|r| r.id == self.id)?;
        let current = match self.timeline_tools.span.get() {
            Some(span) => extend.then_some(span.anchor),
            None => self.current.get(),
        };
        Drag::new(
            &r.transcript,
            current,
            x,
            self.timeline.width(),
            r.media.as_ref()?.duration,
            extend,
        )
    }

    fn select_span(&self, span: Span) {
        self.media.pause();
        self.selection.set_selected(span.anchor as u32);
        self.list
            .scroll_to(span.anchor as u32, gtk::ListScrollFlags::NONE, None);
        self.timeline_tools
            .set_span((span.anchor != span.head).then_some(span));
        self.timeline.queue_draw();
    }

    fn finish_timeline_drag(self: &Rc<Self>, dx: f64) {
        let Some(mut drag) = self.timeline_tools.drag.take() else {
            return;
        };
        self.timeline.queue_draw();
        if !self.ready_to_leave() {
            return;
        }
        if dx.abs() < 3.
            && let Some((i, start)) = drag.edge()
        {
            let r = self.record();
            if let Some(p) = r.transcript.phrases.get(i) {
                self.media.pause();
                self.timeline_tools.edge.set(Some((p.id, start)));
                self.timeline.queue_draw();
            }
            return;
        }
        drag.dx = dx;
        let preview = {
            let lib = self.state.library.borrow();
            let Some(r) = lib.recordings.iter().find(|r| r.id == self.id) else {
                return;
            };
            drag.preview(&r.transcript)
        };
        match preview {
            Preview::Seek { time, index } => {
                self.clear_timeline_selection();
                if let Some(i) = index {
                    self.selection.set_selected(i as u32);
                    self.list
                        .scroll_to(i as u32, gtk::ListScrollFlags::NONE, None);
                }
                if self.media.is_seekable() {
                    self.media
                        .seek((time / self.rate.get() * 1e6).round() as i64);
                }
            }
            Preview::Select(span) => self.select_span(span),
            Preview::Move { index, start, time } => {
                self.media.pause();
                let mut r = self.record();
                let Some(info) = &r.media else { return };
                let old = r.transcript.phrases[index].clone();
                let (a, b) = if start {
                    (time, old.end)
                } else {
                    (old.start, time)
                };
                if (a, b) == (old.start, old.end) {
                    return;
                }
                if r.transcript.retime(index, a, b, info.duration).is_err() {
                    show_error(
                        &self.root,
                        "Проверьте границы: от 0,12 с без перекрытия соседних реплик.",
                    );
                    return;
                }
                self.persist(
                    Action::Edit,
                    Change::range(index, &[old], &r.transcript.phrases[index..=index]),
                );
            }
        }
    }

    fn timeline_gestures(self: &Rc<Self>) {
        use gtk::gdk::{Key, ModifierType};
        let tip = tr(
            "Щёлкните по краю и двигайте его стрелками по 50 мс. Ctrl + щелчок отмечает реплики, Shift + щелчок выделяет диапазон.",
        );
        self.timeline.set_tooltip_text(Some(tip));
        self.timeline
            .update_property(&[gtk::accessible::Property::Label(tip)]);
        self.timeline.set_cursor_from_name(Some("pointer"));
        let motion = gtk::EventControllerMotion::new();
        let weak = Rc::downgrade(self);
        motion.connect_motion(move |event, x, _| {
            if let Some(e) = weak.upgrade()
                && !e.timeline_tools.dragging()
            {
                let extend = event
                    .current_event_state()
                    .contains(ModifierType::SHIFT_MASK);
                let handle = e.timeline_drag(x, extend).is_some_and(|d| d.on_edge());
                e.timeline
                    .set_cursor_from_name(Some(if handle { "ew-resize" } else { "pointer" }));
            }
        });
        self.timeline.add_controller(motion);

        let drag = gtk::GestureDrag::new();
        let weak = Rc::downgrade(self);
        drag.connect_drag_begin(move |event, x, _| {
            if let Some(e) = weak.upgrade()
                && e.ready_to_leave()
            {
                let extend = event
                    .current_event_state()
                    .contains(ModifierType::SHIFT_MASK);
                e.timeline.grab_focus();
                if event
                    .current_event_state()
                    .contains(ModifierType::CONTROL_MASK)
                {
                    let lib = e.state.library.borrow();
                    if let Some(r) = lib.recordings.iter().find(|r| r.id == e.id)
                        && let Some(m) = r.media.as_ref()
                        && let Some(i) = r
                            .transcript
                            .index_at(x * m.duration / e.timeline.width().max(1) as f64)
                    {
                        e.toggle_mark(i);
                    }
                    return;
                }
                e.timeline_tools.drag.set(e.timeline_drag(x, extend));
            }
        });
        let weak = Rc::downgrade(self);
        drag.connect_drag_update(move |_, dx, _| {
            if let Some(e) = weak.upgrade()
                && let Some(mut drag) = e.timeline_tools.drag.get()
            {
                if dx.abs() >= 3. && e.media.is_playing() {
                    e.media.pause();
                }
                drag.dx = dx;
                e.timeline_tools.drag.set(Some(drag));
                e.timeline.queue_draw();
            }
        });
        let weak = Rc::downgrade(self);
        drag.connect_drag_end(move |_, dx, _| {
            if let Some(e) = weak.upgrade() {
                e.finish_timeline_drag(dx);
            }
        });
        let weak = Rc::downgrade(self);
        drag.connect_cancel(move |_, _| {
            if let Some(e) = weak.upgrade() {
                e.timeline_tools.drag.set(None);
                e.timeline.queue_draw();
            }
        });
        self.timeline.add_controller(drag);

        let weak = Rc::downgrade(self);
        self.timeline_tools.fill.connect_clicked(move |_| {
            let Some(e) = weak.upgrade() else { return };
            let span = mark_bounds(&e.timeline_tools.marks.borrow());
            if let Some(span) = span {
                e.select_span(span);
                e.timeline.grab_focus();
            }
        });
        let weak = Rc::downgrade(self);
        self.timeline_tools.merge.connect_clicked(move |_| {
            if let Some(e) = weak.upgrade()
                && e.ready_to_leave()
                && let Some(span) = e.timeline_tools.span.get()
            {
                e.merge_range(span.range());
            }
        });
        let weak = Rc::downgrade(self);
        self.timeline_tools.clear.connect_clicked(move |_| {
            if let Some(e) = weak.upgrade() {
                e.clear_timeline_selection();
                e.timeline.grab_focus();
            }
        });
        let keys = gtk::EventControllerKey::new();
        let weak = Rc::downgrade(self);
        keys.connect_key_pressed(move |_, key, _, mods| {
            let Some(e) = weak.upgrade() else {
                return glib::Propagation::Proceed;
            };
            if e.timeline_tools.dragging() {
                return glib::Propagation::Proceed;
            }
            let span = e.timeline_tools.span.get();
            if matches!(key, Key::Left | Key::Right)
                && mods.is_empty()
                && e.timeline_tools.edge.get().is_some()
                && e.ready_to_leave()
            {
                e.nudge_edge(if key == Key::Left { -0.05 } else { 0.05 });
            } else if key == Key::Return && span.is_some() {
                e.timeline_tools.merge.emit_clicked();
            } else if mods.contains(ModifierType::SHIFT_MASK)
                && matches!(key, Key::Left | Key::Right)
                && let Some(anchor) = e.current.get()
                && e.ready_to_leave()
            {
                let mut span = span.unwrap_or(Span {
                    anchor,
                    head: anchor,
                });
                span.head = if key == Key::Left {
                    span.head.saturating_sub(1)
                } else {
                    (span.head + 1).min(e.model.n_items().saturating_sub(1) as usize)
                };
                e.select_span(span);
            } else {
                return glib::Propagation::Proceed;
            }
            glib::Propagation::Stop
        });
        self.timeline.add_controller(keys);
    }

    fn toggle_mark(&self, index: usize) {
        self.media.pause();
        let tools = &self.timeline_tools;
        let mut marks = tools.marks.borrow_mut();
        if let Some(span) = tools.span.take() {
            marks.extend(span.range());
        }
        if !marks.remove(&index) {
            marks.insert(index);
        }
        tools.edge.set(None);
        let bounds = mark_bounds(&marks);
        let count = marks.len();
        drop(marks);
        if let Some(span) = bounds
            && span.range().len() == count
        {
            tools.set_span(Some(span));
        } else {
            tools.merge.set_visible(false);
            tools.fill.set_visible(bounds.is_some());
            tools.clear.set_visible(count > 0);
        }
        self.timeline.queue_draw();
    }

    fn nudge_edge(self: &Rc<Self>, delta: f64) {
        let Some((id, start)) = self.timeline_tools.edge.get() else {
            return;
        };
        let Some(i) = self.current.get() else { return };
        let mut r = self.record();
        let Some(old) = r.transcript.phrases.get(i).filter(|p| p.id == id).cloned() else {
            return;
        };
        let Some(media) = r.media else { return };
        let at = (if start { old.start } else { old.end }) + delta;
        if r.transcript
            .move_boundary(i, start, (at * 1000.).round() / 1000., media.duration)
            .is_err()
            || r.transcript.phrases[i] == old
        {
            return;
        }
        self.timeline_tools.pending_edge.set(Some((id, start)));
        self.persist(
            Action::Edit,
            Change::range(i, &[old], &r.transcript.phrases[i..=i]),
        );
    }
    pub(super) fn restore_grip(&self) -> bool {
        let Some(edge) = self.timeline_tools.pending_edge.take() else {
            return false;
        };
        self.timeline_tools.edge.set(Some(edge));
        self.timeline.grab_focus();
        self.timeline.queue_draw();
        true
    }
}

fn mark_bounds(marks: &BTreeSet<usize>) -> Option<Span> {
    let anchor = *marks.first()?;
    let head = *marks.last()?;
    (anchor != head).then_some(Span { anchor, head })
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn disjoint_phrase_bounds_cannot_merge_without_filling() {
        let mut marks = BTreeSet::from([0, 2]);
        let range = mark_bounds(&marks).unwrap().range();
        assert_ne!(marks.len(), range.len());
        marks.extend(range.clone());
        assert_eq!(marks.len(), range.len());
        assert_eq!(range, 0..3);
    }
}
