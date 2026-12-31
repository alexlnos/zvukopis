use crate::AppState;
use crate::preferences::tr;
use adw::prelude::*;
use gtk::{gio, glib};
use std::cell::{Cell, RefCell};
use std::rc::Rc;
use std::sync::{
    Arc,
    atomic::{AtomicBool, AtomicU64, Ordering},
};
use zvuk_core::{SpeechModel, models};

// Closing the model dialog does not stop a download already in progress.
thread_local! {
    static OPERATIONS: Cell<usize> = const { Cell::new(0) };
    static REVISION: Cell<usize> = const { Cell::new(0) };
    static ACTIVE: RefCell<Option<adw::Dialog>> = const{ RefCell::new(None) };
}
pub fn busy() -> bool {
    OPERATIONS.get() > 0
}
pub fn revision() -> usize {
    REVISION.get()
}
struct Operation;
impl Operation {
    fn begin() -> Self {
        OPERATIONS.set(OPERATIONS.get() + 1);
        Self
    }
}
impl Drop for Operation {
    fn drop(&mut self) {
        OPERATIONS.set(OPERATIONS.get() - 1);
        REVISION.set(REVISION.get().wrapping_add(1));
    }
}

struct Row {
    info: models::ModelInfo,
    detail: gtk::Label,
    bar: gtk::ProgressBar,
    action: gtk::Button,
    ready: gtk::Box,
    file: gtk::Button,
    found: gtk::Button,
    path: RefCell<Option<std::path::PathBuf>>,
    copying: Cell<bool>,
    installed: Cell<bool>,
    cancel: RefCell<Option<Arc<AtomicBool>>>,
}

struct Panel {
    state: Rc<AppState>,
    dialog: glib::WeakRef<adw::Dialog>,
    heading: gtk::Label,
    intro: gtk::Label,
    rows: Vec<Row>,
}

impl Panel {
    fn update(&self) {
        let has_speech = self.rows.iter().any(|r| r.info.speech && r.installed.get());
        self.heading.set_text(tr(if has_speech {
            "Распознавание речи"
        } else {
            "Выберите модель распознавания"
        }));
        self.intro.set_text(tr(if has_speech {
            "Выбранная модель будет использоваться при импорте. Распознавание работает без интернета."
        } else {
            "Для начала скачайте одну модель речи с Hugging Face. Аудио и видео останутся на компьютере."
        }));
        let selected = self
            .state
            .library
            .borrow()
            .selected_model
            .unwrap_or(SpeechModel::GigaAm4);
        let mut busy = false;
        for row in &self.rows {
            row.file
                .set_visible(row.installed.get() || row.info.model != SpeechModel::Voices);
            row.found.set_visible(
                !row.installed.get()
                    && row.path.borrow().is_some()
                    && row.cancel.borrow().is_none(),
            );
            if row.copying.get() {
                busy = true;
                continue;
            }
            row.file.set_sensitive(row.cancel.borrow().is_none());
            row.found.set_sensitive(true);
            let installed = row.installed.get();
            row.file.set_icon_name(if installed {
                "user-trash-symbolic"
            } else {
                "folder-open-symbolic"
            });
            row.file.set_tooltip_text(Some(tr(if installed {
                "Удалить модель"
            } else {
                "Установить из файла…"
            })));
            if row.cancel.borrow().is_some() {
                busy = true;
                continue;
            }
            let ready = row.installed.get() && (!row.info.speech || row.info.model == selected);
            row.ready.set_visible(ready);
            let (label, enabled) = if row.installed.get() {
                ("Выбрать", self.state.can_save())
            } else {
                ("Скачать", row.info.downloadable)
            };
            row.action.set_label(crate::preferences::tr(label));
            row.action.set_visible(!ready);
            row.action
                .set_tooltip_text(Some(&format!("{} · {}", tr(label), tr(row.info.title))));
            row.action.set_sensitive(enabled);
        }
        if let Some(dialog) = self.dialog.upgrade() {
            // The dialog owns the rows, including cancellation. Keep it alive while
            // hidden and let the very same operation reappear on the next visit.
            ACTIVE.with(|slot| {
                if busy {
                    slot.replace(Some(dialog));
                } else if slot.borrow().as_ref() == Some(&dialog) {
                    slot.take();
                }
            });
        }
    }

    fn activate(self: &Rc<Self>, idx: usize) {
        let row = &self.rows[idx];
        if let Some(flag) = row.cancel.borrow().as_ref() {
            flag.store(true, Ordering::Relaxed);
            row.action.set_sensitive(false);
            return;
        }
        let model = row.info.model;
        let panel = self.clone();
        if row.installed.get() {
            self.state.commit(
                move |doc| {
                    doc.selected_model = Some(model);
                    Ok(())
                },
                move |result| {
                    if let Err(error) = result {
                        panel.rows[idx].detail.set_text(&error);
                    }
                    panel.update();
                },
            );
            return;
        }
        let stop = Arc::new(AtomicBool::new(false));
        row.cancel.replace(Some(stop.clone()));
        row.action.set_label(tr("Отменить"));
        row.action.set_tooltip_text(Some(&format!(
            "{} · {}",
            tr("Отменить загрузку"),
            tr(row.info.title)
        )));
        row.detail.remove_css_class("error");
        row.bar.set_fraction(0.);
        row.bar.set_visible(true);
        row.detail.set_text(tr("Подключение…"));
        self.update();
        let storage = self.state.storage.clone();
        let bytes = Arc::new(AtomicU64::new(0));
        let read = bytes.clone();
        // Silero 6.3 is downloaded as JIT, then converted to a smaller GGUF.
        let total = Arc::new(AtomicU64::new(row.info.bytes));
        let expected = total.clone();
        let weak = Rc::downgrade(self);
        let timer = glib::timeout_add_local(std::time::Duration::from_millis(160), move || {
            let Some(panel) = weak.upgrade() else {
                return glib::ControlFlow::Break;
            };
            let row = &panel.rows[idx];
            let n = read.load(Ordering::Acquire);
            let size = expected.load(Ordering::Relaxed).max(1);
            let ratio = n.min(size) as f64 / size as f64;
            row.bar.set_fraction(ratio);
            if n >= size {
                row.detail.set_text(tr("Проверка SHA-256…"));
            } else if n > 0 {
                row.detail.set_text(&format!(
                    "{} · {:.0}% · {}",
                    tr("Загрузка"),
                    ratio * 100.,
                    glib::format_size(n)
                ));
            }
            glib::ControlFlow::Continue
        });
        let operation = Operation::begin();
        glib::spawn_future_local(async move {
            let _operation = operation;
            let result = gio::spawn_blocking(move || {
                models::install(&storage, model, |n, size| {
                    total.store(size, Ordering::Relaxed);
                    bytes.store(n, Ordering::Release);
                    !stop.load(Ordering::Relaxed)
                })
            })
            .await;
            timer.remove();
            let row = &panel.rows[idx];
            row.cancel.borrow_mut().take();
            row.bar.set_visible(false);
            if !matches!(
                &result,
                Ok(Ok(())) | Ok(Err(zvuk_core::CoreError::DownloadCancelled))
            ) {
                row.detail.add_css_class("error");
            }
            match result {
                Ok(Ok(())) => {
                    crate::preferences::metric(&panel.state, "modelInstall", true, None);
                    row.installed.set(true);
                    row.detail.set_text(tr(row.info.detail));
                }
                Ok(Err(error)) => row.detail.set_text(&error.to_string()),
                Err(_) => row
                    .detail
                    .set_text(tr("Не удалось загрузить модель. Попробуйте ещё раз.")),
            }
            panel.update();
        });
    }

    fn file(self: &Rc<Self>, idx: usize, from_cache: bool) {
        let row = &self.rows[idx];
        let Some(dialog) = self.dialog.upgrade() else {
            return;
        };
        let Some(parent) = dialog.root().and_downcast::<adw::ApplicationWindow>() else {
            return;
        };
        let panel = self.clone();
        let remove = row.installed.get();
        let model = row.info.model;
        let operation = move |path: Option<std::path::PathBuf>| {
            let store = panel.state.storage.clone();
            if remove
                && panel
                    .state
                    .library
                    .borrow()
                    .recordings
                    .iter()
                    .any(|r| r.status == zvuk_core::Stage::Queued || r.status.is_working())
            {
                panel.rows[idx]
                    .detail
                    .set_text(tr("Дождитесь окончания обработки."));
                return;
            }
            panel.rows[idx].copying.set(true);
            panel.rows[idx].file.set_sensitive(false);
            panel.rows[idx].found.set_sensitive(false);
            panel.rows[idx].detail.set_text(tr("Проверяем файлы…"));
            panel.update();
            panel.rows[idx].action.set_sensitive(false);
            let panel = panel.clone();
            let operation = Operation::begin();
            glib::spawn_future_local(async move {
                let _operation = operation;
                let result=gio::spawn_blocking(move||crate::tools::invoke(store.root(),serde_json::json!({
                    "action":if remove{"remove_model"}else{"local_model"},"model":model,"path":path,"confirmed":remove
                }))).await;
                let row = &panel.rows[idx];
                row.copying.set(false);
                if matches!(result, Ok(Ok(_))) {
                    row.installed.set(!remove);
                    row.detail.set_text(tr(row.info.detail));
                } else {
                    row.detail
                        .set_text("Проверьте файл модели и права доступа.");
                }
                panel.update();
            });
        };
        if remove {
            let confirm = adw::AlertDialog::new(
                Some(&format!("Удалить {}?", model.title())),
                Some("Готовые расшифровки останутся в медиатеке."),
            );
            confirm.add_response("cancel", "Отмена");
            confirm.set_close_response("cancel");
            confirm.add_response("remove", "Удалить");
            confirm.set_response_appearance("remove", adw::ResponseAppearance::Destructive);
            confirm.connect_response(Some("remove"), move |_, _| operation(None));
            confirm.present(Some(&parent));
        } else if from_cache {
            let found = row.path.borrow().clone();
            if found.is_some() {
                operation(found);
            }
        } else {
            let picker = gtk::FileDialog::new();
            picker.set_title(&format!(
                "Выберите {}",
                model.filename().unwrap_or_default()
            ));
            picker.open(Some(&parent), None::<&gio::Cancellable>, move |r| {
                if let Ok(file) = r {
                    operation(file.path())
                }
            });
        }
    }
}

pub fn show(state: &Rc<AppState>) {
    let Some(window) = gtk::Window::list_toplevels()
        .into_iter()
        .filter_map(|w| w.downcast::<adw::ApplicationWindow>().ok())
        .find(|w| w.is_active())
    else {
        return;
    };
    if let Some(active) = ACTIVE.with(|d| d.borrow().clone()) {
        active.present(Some(&window));
        return;
    }
    let compact = window.height() < 760;
    let dialog = adw::Dialog::builder()
        .title(tr("Модели"))
        .content_width(754)
        .content_height(if compact { 574 } else { 662 })
        .build();
    let toolbar = adw::ToolbarView::new();
    toolbar.add_top_bar(&adw::HeaderBar::new());
    let content = gtk::Box::new(gtk::Orientation::Vertical, if compact { 8 } else { 12 });
    content.add_css_class("models-content");
    let checking = gtk::Label::new(Some(tr("Проверяем файлы…")));
    content.append(&checking);
    let scroll = gtk::ScrolledWindow::builder()
        .child(&content)
        .hscrollbar_policy(gtk::PolicyType::Never)
        .build();
    toolbar.set_content(Some(&scroll));
    dialog.set_child(Some(&toolbar));
    dialog.present(Some(&window));
    let state = state.clone();
    let storage = state.storage.clone();
    glib::spawn_future_local(async move {
        let Ok(models) = gio::spawn_blocking(move || models::catalog(&storage)).await else {
            checking.set_text("Не удалось проверить модели.");
            return;
        };
        content.remove(&checking);
        let heading = gtk::Label::new(None);
        heading.add_css_class("title-2");
        heading.set_xalign(0.);
        let intro = gtk::Label::new(None);
        intro.set_wrap(true);
        intro.set_xalign(0.);
        intro.add_css_class("secondary");
        content.append(&heading);
        content.append(&intro);
        let group = || {
            let list = gtk::ListBox::new();
            list.set_selection_mode(gtk::SelectionMode::None);
            list.add_css_class("boxed-list");
            content.append(&list);
            list
        };
        let speech = group();
        let extra = gtk::Label::new(Some(tr("Дополнительно")));
        extra.set_xalign(0.);
        extra.set_margin_top(10);
        extra.add_css_class("title-2");
        content.append(&extra);
        let tools = group();
        let mut rows = Vec::new();
        for info in models {
            let line = gtk::Box::new(gtk::Orientation::Horizontal, 14);
            line.set_margin_start(16);
            line.set_margin_end(16);
            line.set_margin_top(if compact { 6 } else { 12 });
            line.set_margin_bottom(if compact { 6 } else { 12 });
            let icon = gtk::Image::from_icon_name(if info.speech {
                "audio-x-generic-symbolic"
            } else if info.model == SpeechModel::Voices {
                "system-users-symbolic"
            } else {
                "audio-input-microphone-symbolic"
            });
            icon.set_pixel_size(21);
            icon.add_css_class("accent");
            line.append(&icon);
            let text = gtk::Box::new(gtk::Orientation::Vertical, 3);
            text.set_hexpand(true);
            let title = gtk::Label::new(Some(tr(info.title)));
            title.set_xalign(0.);
            title.set_wrap(true);
            title.add_css_class("heading");
            let detail = gtk::Label::new(Some(tr(info.detail)));
            detail.set_xalign(0.);
            detail.set_wrap(true);
            detail.add_css_class("secondary");
            detail.set_wrap_mode(gtk::pango::WrapMode::WordChar);
            let bar = gtk::ProgressBar::new();
            bar.set_visible(false);
            text.append(&title);
            text.append(&detail);
            text.append(&bar);
            line.append(&text);
            let size = gtk::Label::new(Some(&if crate::preferences::english() {
                info.size
                    .replace("МБ", "MB")
                    .replace("ГБ", "GB")
                    .replace(',', ".")
            } else {
                info.size.into()
            }));
            size.set_width_chars(8);
            size.set_xalign(1.);
            size.add_css_class("numeric");
            size.add_css_class("secondary");
            line.append(&size);
            let ready = gtk::Box::new(gtk::Orientation::Horizontal, 6);
            ready.set_hexpand(false);
            ready.set_width_request(108);
            let check = gtk::Image::from_icon_name("object-select-symbolic");
            check.set_hexpand(true);
            check.set_halign(gtk::Align::End);
            ready.append(&check);
            let label = gtk::Label::new(Some(tr(if info.speech {
                "Выбрана"
            } else {
                "Готово"
            })));
            label.set_hexpand(true);
            label.set_halign(gtk::Align::Start);
            ready.append(&label);
            ready.add_css_class("success");
            line.append(&ready);
            let action = gtk::Button::new();
            action.set_width_request(108);
            action.set_valign(gtk::Align::Center);
            line.append(&action);
            let found = gtk::Button::with_label(tr("Скопировать"));
            found.set_visible(false);
            found.set_valign(gtk::Align::Center);
            text.append(&found);
            let file = gtk::Button::new();
            file.add_css_class("flat");
            file.set_valign(gtk::Align::Center);
            line.append(&file);
            let item = gtk::ListBoxRow::builder()
                .activatable(false)
                .selectable(false)
                .child(&line)
                .build();
            if info.speech {
                speech.append(&item);
            } else {
                tools.append(&item);
            }
            rows.push(Row {
                installed: Cell::new(info.installed),
                info,
                detail,
                action,
                ready,
                file,
                found,
                path: RefCell::default(),
                copying: Cell::new(false),
                bar,
                cancel: RefCell::default(),
            });
        }
        let panel = Rc::new(Panel {
            rows,
            heading,
            intro,
            state,
            dialog: dialog.downgrade(),
        });
        for (idx, row) in panel.rows.iter().enumerate() {
            let weak = Rc::downgrade(&panel);
            row.file.connect_clicked(move |_| {
                if let Some(p) = weak.upgrade() {
                    p.file(idx, false)
                }
            });
            let weak = Rc::downgrade(&panel);
            row.found.connect_clicked(move |_| {
                if let Some(p) = weak.upgrade() {
                    p.file(idx, true)
                }
            });
            let weak = Rc::downgrade(&panel);
            row.action.connect_clicked(move |_| {
                if let Some(p) = weak.upgrade() {
                    p.activate(idx)
                }
            });
        }
        panel.update();
        let owner = panel.clone();
        dialog.connect_closed(move |_| {
            let _keep_panel = &owner;
        });
        let root = panel.state.storage.root().to_owned();
        let result = gio::spawn_blocking(move || {
            crate::tools::invoke(&root, serde_json::json!({"action":"find_models"}))
        })
        .await;
        if let Ok(Ok(serde_json::Value::Array(items))) = result {
            for item in items {
                if let Some(row) = panel
                    .rows
                    .iter()
                    .find(|r| serde_json::json!(r.info.model) == item["model"])
                    && let Some(path) = item["path"].as_str()
                {
                    row.path.replace(Some(path.into()));
                    row.found.set_tooltip_text(Some(path));
                    row.found.set_label(tr("Скопировать найденную модель"));
                }
            }
            panel.update();
        }
    });
}
