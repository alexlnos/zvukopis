use super::*;
use crate::tools::invoke;
use serde_json::{Value, json};
use std::io::{self, Write};
use std::time::Duration;

#[derive(Default)]
pub(super) struct Update {
    running: Cell<bool>,
    manual: Cell<bool>,
    dialog: glib::WeakRef<adw::Dialog>,
}

// No path or command crosses the sandbox boundary. The optional host
// launcher independently verifies the manifest in its fixed cache location.
fn request_flatpak_install(out: &mut impl Write, version: &str, result: &Value) -> io::Result<()> {
    let digest = result["sha256"].as_str().unwrap_or_default();
    if result["version"] != version
        || version.split('.').count() != 3
        || !version
            .split('.')
            .all(|n| !n.is_empty() && n.len() <= 6 && n.bytes().all(|b| b.is_ascii_digit()))
        || digest.len() != 64
        || !digest
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
    {
        return Err(io::Error::other("invalid Flatpak receipt"));
    }
    writeln!(out, "ZVUKOPIS_INSTALL_FLATPAK {version} {digest}")?;
    out.flush()
}

#[test]
fn flatpak_request_contains_only_verified_version_and_digest() {
    let hash = "ae".repeat(32);
    let receipt = json!({"version":"0.5.0", "sha256":hash, "path":"private"});
    let mut out = vec![];
    assert!(request_flatpak_install(&mut out, "0.4.9", &receipt).is_err());
    assert!(
        request_flatpak_install(
            &mut out,
            "0.5.0",
            &json!({"version":"0.5.0","sha256":"wrong"})
        )
        .is_err()
    );
    assert!(out.is_empty());
    request_flatpak_install(&mut out, "0.5.0", &receipt).unwrap();
    assert_eq!(
        out,
        format!("ZVUKOPIS_INSTALL_FLATPAK 0.5.0 {hash}\n").as_bytes()
    );
}

impl LibraryController {
    pub(super) fn open_flatpak_update(self: &Rc<Self>, version: String, managed: bool) {
        let root = self.state.storage.root().to_owned();
        let weak = Rc::downgrade(self);
        glib::spawn_future_local(async move {
            let requested = version.clone();
            let result = gio::spawn_blocking(move || {
                invoke(
                    &root,
                    json!({
                        "action": "install_update", "confirmed": true, "version": version,
                        "receipt": managed
                    }),
                )
            })
            .await;
            let Some(c) = weak.upgrade() else { return };
            let Ok(Ok(result)) = result else {
                c.show_error(tr("Проверка обновления не прошла."));
                return;
            };
            if !c.ready_for_update() {
                c.show_error(tr(
                    "Сначала закройте редактор и дождитесь окончания обработки.",
                ));
                return;
            }
            let Some(window) = c.content.root().and_downcast::<gtk::Window>() else {
                return;
            };
            if managed {
                let Some(app) = window.application() else {
                    return;
                };
                if request_flatpak_install(&mut io::stdout().lock(), &requested, &result).is_ok() {
                    app.quit();
                } else {
                    c.show_error(tr("Проверка обновления не прошла."));
                }
                return;
            }
            let Some(path) = result.as_str() else {
                c.show_error(tr("Проверка обновления не прошла."));
                return;
            };
            let file = gio::File::for_path(path);
            if let Err(e) = gtk::FileLauncher::new(Some(&file))
                .launch_future(Some(&window))
                .await
                && !e.matches(gtk::DialogError::Dismissed)
                && !e.matches(gio::IOErrorEnum::Cancelled)
            {
                c.show_error(tr("Не удалось открыть установщик Flatpak. Проверьте, поддерживает ли центр приложений пакеты Flatpak."));
            }
        });
    }

    // A manual request can join an automatic check. Closing the dialog only
    // hides the progress; ownership of a transfer stays with the worker.
    pub(super) fn start_update(
        self: &Rc<Self>,
        input: Value,
        automatic: bool,
        done: impl FnOnce(Result<Value, String>, bool) + 'static,
    ) {
        let joined = self.update_state.running.replace(true);
        if !automatic {
            self.update_state.manual.set(true);
            // Skip the progress sheet if the cache or an offline policy can
            // answer immediately, before libadwaita maps the dialog.
            let owner = Rc::downgrade(self);
            glib::timeout_add_local_once(Duration::from_millis(190), move || {
                if let Some(c) = owner.upgrade()
                    && c.update_state.running.get()
                    && c.update_state.manual.get()
                {
                    c.show_update();
                }
            });
        }
        if joined {
            return;
        }
        let weak = Rc::downgrade(self);
        let store = self.state.storage.clone();
        glib::spawn_future_local(async move {
            let outcome = gio::spawn_blocking(move || invoke(store.root(), input))
                .await
                .unwrap_or_else(|_| Err(tr("Проверка обновления не прошла.").to_owned()));
            let Some(owner) = weak.upgrade() else { return };
            let update = &owner.update_state;
            update.running.set(false);
            let silent = !update.manual.replace(false);
            if let Some(dialog) = update.dialog.upgrade()
                && dialog.root().is_some()
            {
                dialog.force_close();
                glib::timeout_future(Duration::from_millis(280)).await;
            }
            update.dialog.set(None);
            done(outcome, silent);
        });
    }

    fn show_update(self: &Rc<Self>) {
        if self
            .update_state
            .dialog
            .upgrade()
            .is_some_and(|d| d.root().is_some())
        {
            return;
        }
        let dialog = adw::Dialog::builder()
            .title(tr("Обновления"))
            .content_width(478)
            .build();
        self.update_state.dialog.set(Some(&dialog));
        let toolbar = adw::ToolbarView::new();
        toolbar.add_top_bar(&adw::HeaderBar::new());
        let body = gtk::Box::new(gtk::Orientation::Vertical, 14);
        body.set_margin_start(24);
        body.set_margin_end(24);
        body.set_margin_top(12);
        body.set_margin_bottom(22);
        let current = gtk::Label::new(Some(&format!(
            "{} {}",
            tr("Версия"),
            env!("CARGO_PKG_VERSION")
        )));
        current.add_css_class("dim-label");
        body.append(&current);
        let status = gtk::Label::new(Some(tr("Проверяем обновления")));
        status.add_css_class("title-3");
        status.set_wrap(true);
        body.append(&status);
        let bar = gtk::ProgressBar::new();
        body.append(&bar);
        let actions = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        actions.set_halign(gtk::Align::Center);
        let pause = gtk::Button::with_label(tr("Приостановить"));
        let cancel = gtk::Button::with_label(tr("Отменить загрузку"));
        let hide = gtk::Button::with_label(tr("В фоне"));
        actions.append(&pause);
        actions.append(&cancel);
        actions.append(&hide);
        body.append(&actions);
        let last = gtk::Label::new(None);
        last.add_css_class("dim-label");
        body.append(&last);
        body.append(&preferences::releases());
        toolbar.set_content(Some(&body));
        dialog.set_child(Some(&toolbar));
        let weak = dialog.downgrade();
        hide.connect_clicked(move |_| {
            if let Some(d) = weak.upgrade() {
                d.close();
            }
        });
        let paused = Rc::new(Cell::new(false));
        for (button, cancelling) in [(&pause, false), (&cancel, true)] {
            button.set_sensitive(false);
            let owner = Rc::downgrade(self);
            let paused = paused.clone();
            button.connect_clicked(move |b| {
                let Some(owner) = owner.upgrade() else {
                    return;
                };
                let command = if cancelling {
                    "cancel"
                } else if paused.get() {
                    "resume"
                } else {
                    "pause"
                };
                b.set_sensitive(false);
                let root = owner.state.storage.root().to_owned();
                let weak = Rc::downgrade(&owner);
                glib::spawn_future_local(async move {
                    if let Ok(Err(e)) = gio::spawn_blocking(move || {
                        invoke(&root, json!({"action":"update_control","command":command}))
                    })
                    .await
                        && let Some(owner) = weak.upgrade()
                        && owner.update_state.running.get()
                    {
                        owner.show_error(&e);
                    }
                });
            });
        }
        dialog.present(self.content.root().as_ref());
        let weak = dialog.downgrade();
        let root = self.state.storage.root().to_owned();
        glib::spawn_future_local(async move {
            while weak.upgrade().is_some_and(|d| d.root().is_some()) {
                let dir = root.clone();
                if let Ok(Ok(s)) =
                    gio::spawn_blocking(move || invoke(&dir, json!({"action":"desktop_status"})))
                        .await
                {
                    let downloading = s["downloading"] == true;
                    let received = s["received"].as_u64().unwrap_or(0);
                    let total = s["total"].as_u64().unwrap_or(0);
                    paused.set(s["paused"] == true);
                    pause.set_label(if paused.get() {
                        tr("Продолжить")
                    } else {
                        tr("Приостановить")
                    });
                    pause.set_sensitive(downloading);
                    cancel.set_sensitive(downloading);
                    last.set_label(&format!(
                        "{}  ·  {}",
                        tr("Последняя проверка"),
                        preferences::date(&s["checked"])
                    ));
                    if downloading && total > 0 {
                        let fraction = (received as f64 / total as f64).clamp(0., 1.);
                        bar.set_fraction(fraction);
                        status.set_label(&format!(
                            "{:.0}%  ·  {} / {}",
                            100. * fraction,
                            glib::format_size(received),
                            glib::format_size(total)
                        ));
                    } else {
                        bar.pulse();
                    }
                }
                glib::timeout_future(Duration::from_millis(260)).await;
            }
        });
    }
}
