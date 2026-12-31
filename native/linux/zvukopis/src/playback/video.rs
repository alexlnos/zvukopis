use super::*;
use crate::AppState;
use crate::preferences::{self, tr};
use std::path::{Path, PathBuf};
use uuid::Uuid;

pub fn captions(
    video: &gtk::Video,
    media: &gtk::MediaFile,
    state: &Rc<AppState>,
    id: Uuid,
    rate: Rc<Cell<f64>>,
) -> gtk::Box {
    let overlay = gtk::Overlay::new();
    overlay.set_child(Some(video));
    let label = gtk::Label::builder()
        .halign(gtk::Align::Center)
        .valign(gtk::Align::End)
        .margin_bottom(38)
        .margin_start(14)
        .margin_end(14)
        .max_width_chars(54)
        .wrap(true)
        .wrap_mode(gtk::pango::WrapMode::WordChar)
        .justify(gtk::Justification::Center)
        .lines(3)
        .ellipsize(gtk::pango::EllipsizeMode::End)
        .can_target(false)
        .visible(false)
        .build();
    label.add_css_class("video-caption");
    overlay.add_overlay(&label);
    let cc = gtk::ToggleButton::builder()
        .label("CC")
        .halign(gtk::Align::End)
        .valign(gtk::Align::Start)
        .margin_top(8)
        .margin_end(8)
        .tooltip_text(tr("Субтитры"))
        .active(preferences::read(state).captions)
        .build();
    cc.add_css_class("cc-button");
    cc.update_property(&[gtk::accessible::Property::Label(tr("Субтитры"))]);
    overlay.add_overlay(&cc);
    let app = state.clone();
    let text = label.downgrade();
    let render = move |m: &gtk::MediaFile, enabled: bool| {
        let Some(label) = text.upgrade() else { return };
        let lib = app.library.borrow();
        let at = m.timestamp() as f64 / 1e6 * rate.get();
        let line = lib
            .recordings
            .iter()
            .find(|r| enabled && r.id == id)
            .and_then(|r| {
                r.transcript
                    .index_at(at)
                    .map(|i| r.transcript.phrases[i].text.as_str())
            })
            .unwrap_or("");
        if label.text() != line {
            label.set_text(line);
        }
        label.set_visible(!line.is_empty());
    };
    let on = cc.downgrade();
    let render = Rc::new(render);
    let draw = render.clone();
    media.connect_timestamp_notify(move |m| {
        if let Some(b) = on.upgrade() {
            draw(m, b.is_active());
        }
    });
    let stream = media.downgrade();
    let state = state.clone();
    cc.connect_toggled(move |button| {
        if let Some(m) = stream.upgrade() {
            render(&m, button.is_active());
        }
        if let Ok(mut settings) = zvuk_core::desktop::preferences(&state.storage) {
            settings.captions = button.is_active();
            let _ = zvuk_core::desktop::run(
                &state.storage,
                "configure",
                serde_json::json!({"settings":settings}),
            );
        }
    });
    let expand = icon("view-fullscreen-symbolic", "На весь экран");
    expand.add_css_class("cc-button");
    expand.set_halign(gtk::Align::Start);
    expand.set_valign(gtk::Align::Start);
    expand.set_margin_start(8);
    expand.set_margin_top(8);
    overlay.add_overlay(&expand);
    let host = gtk::Box::new(gtk::Orientation::Vertical, 0);
    host.append(&overlay);
    let holder = host.downgrade();
    let layer = overlay.downgrade();
    let stream = media.downgrade();
    expand.connect_clicked(move |btn| {
        let (Some(container), Some(layer), Some(media)) =
            (holder.upgrade(), layer.upgrade(), stream.upgrade())
        else {
            return;
        };
        if container.first_child().is_none() {
            if let Some(fullscreen) = layer.root().and_downcast::<gtk::Window>() {
                fullscreen.close();
            }
            return;
        }
        let Some(parent) = container.root().and_downcast::<gtk::Window>() else {
            return;
        };
        let fullscreen = gtk::Window::builder()
            .transient_for(&parent)
            .modal(true)
            .destroy_with_parent(true)
            .decorated(false)
            .build();
        let playing = media.is_playing();
        container.remove(&layer);
        fullscreen.set_child(Some(&layer));
        btn.set_icon_name("view-restore-symbolic");
        btn.set_tooltip_text(Some(tr("Вернуться к тексту")));
        let keys = gtk::EventControllerKey::new();
        let weak = fullscreen.downgrade();
        keys.connect_key_pressed(move |_, key, _, _| {
            if key == gtk::gdk::Key::Escape {
                if let Some(window) = weak.upgrade() {
                    window.close();
                }
                glib::Propagation::Stop
            } else {
                glib::Propagation::Proceed
            }
        });
        fullscreen.add_controller(keys);
        let player = media.clone();
        let button = btn.clone();
        fullscreen.connect_close_request(move |window| {
            let resume = player.is_playing();
            window.set_child(None::<&gtk::Widget>);
            container.append(&layer);
            button.set_icon_name("view-fullscreen-symbolic");
            button.set_tooltip_text(Some(tr("На весь экран")));
            if resume {
                super::play(&player);
            }
            glib::Propagation::Proceed
        });
        fullscreen.fullscreen();
        fullscreen.present();
        if playing {
            super::play(&media);
        }
    });
    host
}

async fn convert(
    path: &Path,
    video: bool,
    rate: f64,
    selector: &glib::WeakRef<gtk::DropDown>,
) -> Option<(PathBuf, Option<tempfile::TempDir>)> {
    if rate == 1. {
        return Some((path.to_owned(), None));
    }
    let dir = tempfile::tempdir().ok()?;
    let output = dir
        .path()
        .join(if video { "speed.mp4" } else { "speed.m4a" });
    // Scale video timestamps without re-encoding where the source codec permits.
    for remux in [true, false] {
        use std::ffi::OsStr;
        let mut args = vec![
            "ffmpeg",
            "-nostdin",
            "-y",
            "-loglevel",
            "error",
            "-protocol_whitelist",
            "file,pipe",
        ];
        let scale = format!("{}", 1. / rate);
        let tempo = format!("atempo={rate}");
        let setpts = format!("setpts=PTS/{rate}");
        if video && remux {
            args.extend(["-itsscale:v", &scale]);
        }
        args.extend([
            "-i",
            path.to_str()?,
            "-map",
            "0:a:0",
            "-af",
            &tempo,
            "-c:a",
            "aac",
        ]);
        if video {
            args.extend(["-map", "0:v:0"]);
            if remux {
                args.extend(["-c:v", "copy"]);
            } else {
                args.extend(["-vf", &setpts, "-c:v", "libx264", "-preset", "ultrafast"]);
            }
        }
        args.push(output.to_str()?);
        let cmd = args.into_iter().map(OsStr::new).collect::<Vec<_>>();
        let process = gio::Subprocess::newv(&cmd, gio::SubprocessFlags::STDERR_SILENCE).ok()?;
        let weak = selector.clone();
        let worker = process.clone();
        let timer = glib::timeout_add_local(std::time::Duration::from_millis(200), move || {
            if weak.upgrade().is_none() {
                worker.force_exit();
            }
            glib::ControlFlow::Continue
        });
        let result = process.wait_check_future().await;
        timer.remove();
        if result.is_ok() {
            return Some((output, Some(dir)));
        }
        if !video || selector.upgrade().is_none() {
            break;
        }
    }
    None
}

pub fn speed_menu(
    media: &gtk::MediaFile,
    state: &Rc<AppState>,
    id: Uuid,
    speed: Rc<Cell<f64>>,
) -> gtk::DropDown {
    let selector = preferences::speed_menu(1.);
    let default = preferences::speed_index(preferences::read(state).speed);
    let started = Cell::new(false);
    let initial = Rc::new(Cell::new(false));
    let apply_default = initial.clone();
    let weak = selector.downgrade();
    selector.set_sensitive(false);
    media.connect_prepared_notify(move |m| {
        if let Some(s) = weak.upgrade() {
            s.set_sensitive(m.is_prepared());
            if m.is_prepared() && !started.replace(true) {
                apply_default.set(true);
                s.set_selected(default);
                apply_default.set(false);
            }
        }
    });
    let weak = media.downgrade();
    let app = state.clone();
    let preview = Rc::new(RefCell::new(None));
    selector.connect_selected_notify(move |dropdown| {
        let Some(media) = weak.upgrade() else { return };
        let Some(&rate) = preferences::SPEEDS.get(dropdown.selected() as usize) else {
            return;
        };
        if rate == speed.get() {
            return;
        }
        let lib = app.library.borrow();
        let Some(r) = lib.recordings.iter().find(|r| r.id == id) else {
            return;
        };
        let Some(path) = app.storage.copy(r) else {
            return;
        };
        let video = r.media.as_ref().is_some_and(|m| m.video);
        dropdown.set_sensitive(false);
        dropdown.set_tooltip_text(Some(tr("Готовим временную копию для выбранной скорости…")));
        let weak = dropdown.downgrade();
        let speed = speed.clone();
        let preview = preview.clone();
        let remember = (!initial.get()).then(|| app.clone());
        glib::spawn_future_local(async move {
            let converted = convert(&path, video, rate, &weak).await;
            let Some(menu) = weak.upgrade() else { return };
            menu.set_tooltip_text(Some(tr("Скорость воспроизведения")));
            menu.set_sensitive(true);
            let Some((target, dir)) = converted else {
                menu.set_selected(preferences::speed_index(speed.get()));
                let dialog = adw::AlertDialog::new(
                    Some(tr(
                        "Не удалось изменить скорость. Проверьте кодеки и место на диске.",
                    )),
                    None,
                );
                dialog.add_response("ok", "OK");
                dialog.present(menu.root().as_ref());
                return;
            };
            let at = media.timestamp().max(0) as f64 * speed.get();
            let playing = media.is_playing();
            media.pause();
            media.clear();
            speed.set(rate);
            media.set_filename(Some(target));
            if at > 0. {
                resume(&media, (at / rate).round() as i64);
            }
            if playing {
                super::play(&media);
            }
            preview.replace(dir);
            if let Some(app) = remember
                && let Ok(mut settings) = zvuk_core::desktop::preferences(&app.storage)
            {
                settings.speed = rate;
                let _ = zvuk_core::desktop::run(
                    &app.storage,
                    "configure",
                    serde_json::json!({"settings":settings}),
                );
            }
        });
    });
    selector
}
