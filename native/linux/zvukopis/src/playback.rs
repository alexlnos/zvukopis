mod video;
use adw::prelude::*;
use gtk::{gio, glib};
use std::cell::{Cell, RefCell};
use std::rc::Rc;
pub use video::{captions, speed_menu};
use zvuk_core::export::clock;

// All windows share one recording. Weak handles keep detached editors,
// previews and voice samples under the same guard without extending their lives.
thread_local! {
    static GUARD:Cell<bool> = const { Cell::new(false) };
    static STREAMS:RefCell<Vec<(glib::WeakRef<gtk::MediaFile>,bool)>>=const{RefCell::new(Vec::new())};
    static CONTROLS:RefCell<Vec<glib::WeakRef<gtk::Widget>>>=const{RefCell::new(Vec::new())};
}
pub fn guarded() -> bool {
    GUARD.get()
}

pub fn guard(enabled: bool) {
    if GUARD.replace(enabled) == enabled {
        return;
    }
    STREAMS.with_borrow_mut(|streams| {
        streams.retain_mut(|(weak, muted)| {
            let Some(m) = weak.upgrade() else {
                return false;
            };
            if enabled {
                *muted = m.is_muted();
                if m.is_prepared() {
                    m.set_muted(true);
                }
                if m.is_playing() {
                    m.pause();
                }
            } else if m.file().is_some() {
                m.set_muted(*muted);
            }
            true
        })
    });
    CONTROLS.with_borrow_mut(|buttons| {
        buttons.retain(|w| {
            let Some(button) = w.upgrade() else {
                return false;
            };
            button.set_sensitive(!enabled);
            true
        })
    });
}
pub fn control(w: &impl IsA<gtk::Widget>) {
    let widget = w.as_ref();
    widget.set_sensitive(!guarded());
    CONTROLS.with_borrow_mut(|buttons| {
        buttons.retain(|w| w.upgrade().is_some());
        buttons.push(widget.downgrade());
    });
}

pub fn stream() -> gtk::MediaFile {
    let media = gtk::MediaFile::new();
    STREAMS.with_borrow_mut(|streams| {
        streams.retain(|(w, _)| w.upgrade().is_some());
        streams.push((media.downgrade(), media.is_muted()));
    });
    media.connect_prepared_notify(|m| {
        if guarded() && m.is_prepared() {
            m.set_muted(true);
        }
    });
    // GTK's built-in video controls can initiate playback directly.
    media.connect_playing_notify(|m| {
        if guarded() && m.is_playing() {
            m.pause();
        }
    });
    media.connect_muted_notify(|m| {
        if guarded() && m.is_prepared() && !m.is_muted() {
            m.set_muted(true);
        }
    });
    media
}

pub fn play(media: &gtk::MediaFile) {
    if !guarded() {
        media.play();
    }
}

pub fn icon(name: &str, label: &str) -> gtk::Button {
    let label = crate::preferences::tr(label);
    let button = gtk::Button::from_icon_name(name);
    button.set_tooltip_text(Some(label));
    button.update_property(&[gtk::accessible::Property::Label(label)]);
    button.set_valign(gtk::Align::Center);
    button
}

fn seek(media: &gtk::MediaFile, seconds: f64) {
    if media.is_seekable() {
        let time = (seconds * 1_000_000.).round() as i64;
        media.seek(time.clamp(0, media.duration().max(0)));
    }
}

pub fn resume(media: &gtk::MediaFile, at: i64) {
    let seek = move |m: &gtk::MediaFile| {
        if m.is_seekable() {
            m.seek(at.clamp(0, m.duration().max(0)));
        }
    };
    if media.is_prepared() {
        seek(media);
        return;
    }
    if at <= 0 {
        return;
    }
    let pending = Rc::new(RefCell::new(None));
    let slot = pending.clone();
    let id = media.connect_prepared_notify(move |m| {
        if m.is_prepared() {
            if let Some(id) = slot.take() {
                m.disconnect(id);
            }
            seek(m);
        }
    });
    pending.replace(Some(id));
}

pub fn controls(media: &gtk::MediaFile, phrase: &gtk::Button, speed: Rc<Cell<f64>>) -> gtk::Box {
    let row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    row.set_halign(gtk::Align::Center);
    let skip = |offset: f64, label: &str| {
        let button = gtk::Button::with_label(label);
        let media = media.clone();
        let speed = speed.clone();
        button.connect_clicked(move |_| {
            seek(
                &media,
                media.timestamp() as f64 / 1e6 + offset / speed.get(),
            )
        });
        button
    };
    let play = icon("media-playback-start-symbolic", "Воспроизвести");
    control(&play);
    control(phrase);
    play.add_css_class("suggested-action");
    play.connect_clicked({
        let media = media.clone();
        move |_| {
            if media.is_playing() {
                media.pause()
            } else {
                crate::playback::play(&media)
            }
        }
    });
    let weak = play.downgrade();
    media.connect_playing_notify(move |m| {
        if let Some(button) = weak.upgrade() {
            let (symbol, label) = if m.is_playing() {
                ("media-playback-pause-symbolic", "Пауза")
            } else {
                ("media-playback-start-symbolic", "Воспроизвести")
            };
            button.set_icon_name(symbol);
            let label = crate::preferences::tr(label);
            button.set_tooltip_text(Some(label));
            button.update_property(&[gtk::accessible::Property::Label(label)]);
        }
    });
    let mute = icon("audio-volume-high-symbolic", "Включить или выключить звук");
    control(&mute);
    mute.connect_clicked({
        let media = media.clone();
        move |button| {
            media.set_muted(!media.is_muted());
            button.set_icon_name(if media.is_muted() {
                "audio-volume-muted-symbolic"
            } else {
                "audio-volume-high-symbolic"
            });
        }
    });
    row.append(&skip(-5., crate::preferences::tr("−5 с")));
    row.append(&play);
    row.append(&skip(5., crate::preferences::tr("+5 с")));
    row.append(phrase);
    row.append(&mute);
    let weak = row.downgrade();
    row.set_sensitive(false);
    media.connect_prepared_notify(move |m| {
        if let Some(row) = weak.upgrade() {
            row.set_sensitive(m.is_prepared());
        }
    });
    row
}

pub fn audio(media: &gtk::MediaFile, path: std::path::PathBuf, speed: Rc<Cell<f64>>) -> gtk::Box {
    let panel = gtk::Box::new(gtk::Orientation::Vertical, 6);
    let chart = gtk::DrawingArea::builder()
        .content_height(100)
        .hexpand(true)
        .build();
    let data = Rc::new(RefCell::new(Vec::<u8>::new()));
    let weak = chart.downgrade();
    let peaks = data.clone();
    glib::spawn_future_local(async move {
        let result = gio::spawn_blocking(move || {
            let mut bytes = Vec::new();
            use std::io::Read;
            std::fs::File::open(path)?
                .take(16_000_000)
                .read_to_end(&mut bytes)?;
            // Limit draw cost for long recordings. wave.bin stores one peak per 20 ms.
            let step = bytes.len().div_ceil(1024).max(1);
            Ok::<Vec<u8>, std::io::Error>(
                bytes
                    .chunks(step)
                    .filter_map(|c| c.iter().max().copied())
                    .collect(),
            )
        })
        .await;
        if let (Some(chart), Ok(Ok(bytes))) = (weak.upgrade(), result) {
            peaks.replace(bytes);
            chart.queue_draw();
        }
    });
    chart.add_css_class("accent");
    chart.set_draw_func(move |area, cr, w, h| {
        let data = data.borrow();
        let count = (w / 5).max(1) as usize;
        let color = area.color();
        cr.set_source_rgba(
            color.red() as f64,
            color.green() as f64,
            color.blue() as f64,
            0.9,
        );
        cr.set_line_width(3.);
        cr.set_line_cap(gtk::cairo::LineCap::Round);
        for i in 0..count {
            let x = (i as f64 + 0.5) * w as f64 / count as f64;
            let peak = data[i * data.len() / count..(i + 1) * data.len() / count]
                .iter()
                .max()
                .copied()
                .unwrap_or(0);
            let y = (h as f64 - 6.) * f64::from(peak) / 510.;
            cr.move_to(x, h as f64 / 2. - y);
            cr.line_to(x, h as f64 / 2. + y + 0.2);
        }
        let _ = cr.stroke();
    });
    let tap = gtk::GestureClick::new();
    tap.connect_pressed({
        let media = media.clone();
        move |gesture, _, x, _| {
            if let Some(widget) = gesture.widget() {
                seek(
                    &media,
                    x / f64::from(widget.width().max(1)) * media.duration() as f64 / 1e6,
                );
            }
        }
    });
    chart.add_controller(tap);
    chart.set_cursor_from_name(Some("pointer"));
    let scale = gtk::Scale::with_range(gtk::Orientation::Horizontal, 0., 1., 0.1);
    scale.update_property(&[gtk::accessible::Property::Label("Позиция воспроизведения")]);
    scale.set_draw_value(false);
    let time = gtk::Box::new(gtk::Orientation::Horizontal, 4);
    let at = gtk::Label::new(Some("00:00"));
    at.set_hexpand(true);
    at.set_xalign(0.);
    let end = gtk::Label::new(Some("00:00"));
    time.add_css_class("numeric");
    time.append(&at);
    time.append(&end);
    scale.connect_change_value({
        let media = media.clone();
        move |_, _, value| {
            seek(&media, value);
            glib::Propagation::Proceed
        }
    });
    let slider = scale.downgrade();
    let elapsed = at.downgrade();
    let total = end.downgrade();
    let rate = speed.clone();
    media.connect_timestamp_notify(move |m| {
        let value = m.timestamp().max(0) as f64 / 1e6;
        if let Some(at) = elapsed.upgrade() {
            at.set_text(&clock(value * rate.get(), false));
        }
        if let Some(slider) = slider.upgrade() {
            slider.set_value(value);
        }
    });
    let slider = scale.downgrade();
    media.connect_duration_notify(move |m| {
        let duration = (m.duration() as f64 / 1e6).max(0.1);
        if let Some(total) = total.upgrade() {
            total.set_text(&clock(duration * speed.get(), false));
        }
        if let Some(slider) = slider.upgrade() {
            slider.set_range(0., duration);
        }
    });
    panel.append(&chart);
    panel.append(&scale);
    panel.append(&time);
    panel
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    #[ignore = "requires an isolated GTK display"]
    fn system_capture_blocks_existing_and_new_players_preserves_mute() {
        gtk::init().unwrap();
        let fixture = tempfile::tempdir().unwrap();
        let video = fixture.path().join("silent.mp4");
        assert!(
            std::process::Command::new("ffmpeg")
                .args([
                    "-nostdin",
                    "-v",
                    "error",
                    "-f",
                    "lavfi",
                    "-i",
                    "color=s=80x80:d=5",
                    "-an",
                    "-c:v",
                    "libx264"
                ])
                .arg(&video)
                .status()
                .unwrap()
                .success()
        );
        let player = || {
            let media = stream();
            media.set_filename(Some(&video));
            let ctx = glib::MainContext::default();
            let until = std::time::Instant::now() + std::time::Duration::from_secs(6);
            while !media.is_prepared() && std::time::Instant::now() < until {
                ctx.iteration(false);
                std::thread::sleep(std::time::Duration::from_millis(5));
            }
            assert!(media.is_prepared());
            media
        };
        let editor = player();
        let detached = player();
        play(&editor);
        assert!(editor.is_playing());
        detached.set_muted(true);
        let control_a = gtk::Button::new();
        control(&control_a);
        guard(true);
        guard(true);
        assert!(guarded() && !editor.is_playing() && editor.is_muted() && detached.is_muted());
        assert!(!control_a.is_sensitive());
        let preview = player();
        let control_b = gtk::Button::new();
        control(&control_b);
        preview.set_muted(false);
        play(&preview);
        assert!(preview.is_muted() && !preview.is_playing() && !control_b.is_sensitive());
        guard(false);
        guard(false);
        assert!(!guarded() && !editor.is_muted() && detached.is_muted() && !preview.is_muted());
        assert!(control_a.is_sensitive() && control_b.is_sensitive());
    }
}
