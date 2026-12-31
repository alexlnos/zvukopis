use crate::AppState;
use adw::prelude::*;
use gtk::gio;
use serde_json::json;
use std::cell::Cell;
use std::rc::Rc;
use std::sync::LazyLock;
use zvuk_core::desktop::Preferences;

static TEXT: LazyLock<std::collections::HashMap<String, String>> =
    LazyLock::new(|| serde_json::from_str(include_str!("../../../en.json")).unwrap());
thread_local! {static ENGLISH:Cell<bool>=const{Cell::new(false)};}

pub fn tr(text: &str) -> &str {
    if english() {
        TEXT.get(text).map(String::as_str).unwrap_or(text)
    } else {
        text
    }
}
pub fn english() -> bool {
    ENGLISH.with(Cell::get)
}
pub fn read(state: &AppState) -> Preferences {
    zvuk_core::desktop::preferences(&state.storage).unwrap_or_else(|_| Preferences {
        usage: false,
        diagnostics: false,
        updates: false,
        ..Default::default()
    })
}
pub fn apply(p: &Preferences) {
    ENGLISH.with(|f| {
        f.set(if p.system_language {
            system_english()
        } else {
            p.english
        })
    });
    adw::StyleManager::default().set_color_scheme(match p.theme {
        1 => adw::ColorScheme::ForceLight,
        2 => adw::ColorScheme::ForceDark,
        _ => adw::ColorScheme::Default,
    });
}
pub fn metric(state: &AppState, operation: &'static str, success: bool, seconds: Option<f64>) {
    if std::env::var_os("ZVUKOPIS_LIBRARY").is_some() || cfg!(debug_assertions) {
        return;
    }
    let store = state.storage.clone();
    gio::spawn_blocking(move || {
        let _ = zvuk_core::desktop::run(
            &store,
            "metric",
            json!({"operation":operation,"success":success,"seconds":seconds}),
        );
    });
}

pub const SPEEDS: [f64; 6] = [0.5, 0.75, 1., 1.25, 1.5, 2.];

pub fn speed_index(rate: f64) -> u32 {
    SPEEDS.iter().position(|v| *v == rate).unwrap_or(2) as u32
}

pub fn speed_menu(rate: f64) -> gtk::DropDown {
    let labels = if english() {
        ["0.5×", "0.75×", "1×", "1.25×", "1.5×", "2×"]
    } else {
        ["0,5×", "0,75×", "1×", "1,25×", "1,5×", "2×"]
    };
    let speed = gtk::DropDown::from_strings(&labels);
    speed.set_selected(speed_index(rate));
    speed.set_tooltip_text(Some(tr("Скорость воспроизведения")));
    speed
}

pub fn notify(state: &AppState, message: &str) {
    if !crate::playback::guarded()
        && read(state).notifications
        && let Some(app) = gio::Application::default()
    {
        let notice = gio::Notification::new(tr("Звукопись"));
        notice.set_body(Some(tr(message)));
        app.send_notification(None, &notice);
    }
}

pub fn change(state: &AppState, edit: impl FnOnce(&mut Preferences)) {
    if let Ok(mut settings) = zvuk_core::desktop::preferences(&state.storage) {
        edit(&mut settings);
        let _ = zvuk_core::desktop::run(&state.storage, "configure", json!({"settings":settings}));
    }
}

fn system_english() -> bool {
    gtk::glib::language_names()
        .iter()
        .find_map(|name| {
            if name.starts_with("ru") {
                Some(false)
            } else if name.starts_with("en") {
                Some(true)
            } else {
                None
            }
        })
        .unwrap_or(false)
}

fn localized(label: &str) -> String {
    if english() {
        return tr(label).to_string();
    }
    TEXT.iter()
        .find_map(|(ru, en)| (en == label).then_some(ru.clone()))
        .unwrap_or_else(|| label.into())
}

// Only app-owned controls are translated. Project titles, speaker names,
// transcript rows, file paths, chat content and unsaved entries are user data.
fn relabel(widget: &gtk::Widget) {
    if widget.is::<gtk::TextView>()
        || widget.is::<gtk::Entry>()
        || widget.is::<gtk::ListView>()
        || widget.is::<gtk::GridView>()
        || widget.is::<gtk::DropDown>()
        || widget.has_css_class("sidebar")
    {
        return;
    }
    if let Some(search) = widget.downcast_ref::<gtk::SearchEntry>() {
        if let Some(p) = search.placeholder_text() {
            search.set_placeholder_text(Some(&localized(&p)));
        }
        return;
    }
    if let Some(label) = widget.downcast_ref::<gtk::Label>()
        && (widget.has_css_class("translated")
            || widget.has_css_class("brand")
            || widget.has_css_class("title-2"))
    {
        label.set_label(&localized(&label.label()));
    }
    if let Some(text) = widget.tooltip_text() {
        widget.set_tooltip_text(Some(&localized(&text)));
    }
    if let Some(button) = widget.downcast_ref::<gtk::Button>()
        && let Some(label) = button.label()
    {
        let title = localized(&label);
        if title != label.as_str() {
            button.set_label(&title);
        }
    }
    if let Some(button) = widget.downcast_ref::<gtk::CheckButton>()
        && let Some(label) = button.label()
    {
        button.set_label(Some(&localized(&label)));
    }
    if let Some(button) = widget.downcast_ref::<gtk::MenuButton>()
        && let Some(label) = button.label()
    {
        button.set_label(&localized(&label));
    }
    let mut child = widget.first_child();
    while let Some(item) = child {
        child = item.next_sibling();
        relabel(&item);
    }
}

pub(crate) fn date(value: &serde_json::Value) -> String {
    value
        .as_i64()
        .and_then(|t| gtk::glib::DateTime::from_unix_local(t).ok())
        .and_then(|d| {
            d.format(if english() {
                "%Y-%m-%d %H:%M"
            } else {
                "%d.%m.%Y %H:%M"
            })
            .ok()
        })
        .map(|s| s.to_string())
        .unwrap_or_else(|| tr("Нет данных").into())
}

pub(crate) fn releases() -> gtk::LinkButton {
    gtk::LinkButton::with_label(
        "https://github.com/alexlnos/zvukopis/releases",
        tr("Все выпуски"),
    )
}

fn delivery(status: &serde_json::Value) -> String {
    match status["success"].as_bool() {
        Some(good) => format!(
            "{}  ·  {}",
            tr(if good {
                "Доставлено"
            } else {
                "Не доставлено"
            }),
            date(&status["time"])
        ),
        None => tr("Нет данных").to_string(),
    }
}

fn group(page: &adw::PreferencesPage, title: &str) -> adw::PreferencesGroup {
    let group = adw::PreferencesGroup::builder().title(tr(title)).build();
    page.add(&group);
    group
}
fn option(group: &adw::PreferencesGroup, title: &str, enabled: bool) -> adw::SwitchRow {
    let row = adw::SwitchRow::builder()
        .title(tr(title))
        .active(enabled)
        .build();
    group.add(&row);
    row
}
fn row(
    group: &adw::PreferencesGroup,
    title: &str,
    suffix: &impl IsA<gtk::Widget>,
) -> adw::ActionRow {
    let row = adw::ActionRow::builder().title(tr(title)).build();
    suffix.set_valign(gtk::Align::Center);
    row.add_suffix(suffix);
    group.add(&row);
    row
}
fn action(group: &adw::PreferencesGroup, title: &str, icon: &str) -> adw::ActionRow {
    let button = crate::playback::icon(icon, title);
    button.add_css_class("flat");
    let row = row(group, title, &button);
    row.set_activatable(true);
    let weak = row.downgrade();
    button.connect_clicked(move |_| {
        if let Some(row) = weak.upgrade() {
            adw::prelude::ActionRowExt::activate(&row);
        }
    });
    row
}

pub fn show(
    state: &Rc<AppState>,
    window: &adw::ApplicationWindow,
    changed: impl Fn() + 'static,
    update: impl Fn() + 'static,
) {
    let old = read(state);
    let d = adw::Dialog::builder()
        .title(tr("Настройки"))
        .content_width(640)
        .content_height(684)
        .build();
    let toolbar = adw::ToolbarView::new();
    let header = adw::HeaderBar::new();
    let save = gtk::Button::with_label(tr("Сохранить"));
    save.add_css_class("suggested-action");
    header.pack_end(&save);
    toolbar.add_top_bar(&header);
    let stack = gtk::Stack::builder()
        .hhomogeneous(false)
        .vhomogeneous(false)
        .vexpand(true)
        .build();
    let tabs = gtk::StackSwitcher::builder()
        .stack(&stack)
        .halign(gtk::Align::Center)
        .margin_top(10)
        .margin_bottom(4)
        .build();
    let panel = gtk::Box::new(gtk::Orientation::Vertical, 0);
    panel.append(&tabs);
    panel.append(&stack);
    toolbar.set_content(Some(&panel));
    d.set_child(Some(&toolbar));
    let page = |id: &str, title: &str| {
        let p = adw::PreferencesPage::new();
        stack.add_titled(&p, Some(id), tr(title));
        p
    };
    let main = page("general", "Основные");
    let appearance = group(&main, "Интерфейс");
    let locale = gtk::DropDown::from_strings(&[tr("Как в системе"), "Русский", "English"]);
    locale.set_selected(if old.system_language {
        0
    } else {
        1 + u32::from(old.english)
    });
    row(&appearance, "Язык", &locale);
    let theme = gtk::DropDown::from_strings(&[tr("Системная"), tr("Светлая"), tr("Тёмная")]);
    theme.set_selected(old.theme.into());
    row(&appearance, "Оформление", &theme);
    let notifications = option(&appearance, "Уведомлять о готовности", old.notifications);
    let player = group(&main, "Плеер");
    let speed = speed_menu(old.speed);
    row(&player, "Скорость по умолчанию", &speed);
    let captions = option(&player, "Субтитры в видеоплеере", old.captions);
    let follow = option(&player, "Следить за текстом", old.follow);
    let help = group(&main, "Горячие клавиши");
    help.set_description(Some(tr("Ctrl+K — поиск, Ctrl+O — импорт, Ctrl+Shift+R — встреча, Ctrl+N — проект. В редакторе Ctrl+F — найти, Ctrl+Enter — сохранить реплику, Ctrl+Z — отменить правку.")));
    let library = page("library", "Медиатека");
    let files = group(&library, "Записи и модели");
    let folder = action(&files, "Открыть папку медиатеки", "folder-open-symbolic");
    let path = state.storage.root().to_owned();
    folder.connect_activated(move |r| {
        let Some(parent) = r.root().and_downcast::<gtk::Window>() else {
            return;
        };
        let path = path.clone();
        gtk::glib::spawn_future_local(async move {
            let target = gio::File::for_path(&path);
            if std::fs::create_dir_all(path).is_err()
                || gtk::FileLauncher::new(Some(&target))
                    .launch_future(Some(&parent))
                    .await
                    .is_err()
            {
                let problem = adw::AlertDialog::new(Some(tr("Не удалось открыть папку.")), None);
                problem.add_response("ok", "OK");
                problem.present(Some(&parent));
            }
        });
    });
    let models = action(&files, "Модели", "folder-download-symbolic");
    let owner = state.clone();
    models.connect_activated(move |_| crate::models::show(&owner));
    let speakers = option(&files, "Спикеры при импорте", old.speakers);
    let profiles = action(&files, "Знакомые голоса…", "system-users-symbolic");
    let owner = state.clone();
    profiles.connect_activated(move |host| crate::editor::profiles(&owner, host));
    let service = group(&library, "Протокол и чат");
    let assistant = action(&service, "Протокол и чат…", "network-server-symbolic");
    let owner = state.clone();
    assistant.connect_activated(move |host| crate::editor::assistant_connection(&owner, host));
    let masked = option(&service, "Заменить подписи спикеров номерами", old.masked);

    let system = page("system", "Система");
    let metrics = group(&system, "Диагностика");
    metrics.set_description(Some(tr("Диагностика не содержит текст, пути и медиа. В статистике используется случайный номер установки. Срок хранения — 90 дней.")));
    let diagnostics = option(&metrics, "Диагностика ошибок", old.diagnostics);
    let usage = option(&metrics, "Статистика использования", old.usage);
    let upgrades = group(&system, "Обновления");
    let updates = option(&upgrades, "Автоматические обновления", old.updates);
    let check = action(&upgrades, "Проверить обновления", "view-refresh-symbolic");
    check.connect_activated(move |_| update());
    let version = row(
        &upgrades,
        &format!("{}  {}", tr("Версия"), env!("CARGO_PKG_VERSION")),
        &releases(),
    );
    let root = state.storage.root().to_owned();
    let usage_state = usage.downgrade();
    let diagnostic_state = diagnostics.downgrade();
    let version = version.downgrade();
    let visible = d.downgrade();
    gtk::glib::spawn_future_local(async move {
        while visible.upgrade().is_some_and(|d| d.root().is_some()) {
            let dir = root.clone();
            if let Ok(Ok(s)) = gio::spawn_blocking(move || {
                crate::tools::invoke(&dir, json!({"action":"desktop_status"}))
            })
            .await
            {
                if let Some(r) = usage_state.upgrade() {
                    r.set_subtitle(&delivery(&s["usage"]));
                }
                if let Some(r) = diagnostic_state.upgrade() {
                    r.set_subtitle(&delivery(&s["diagnostics"]));
                }
                if let Some(r) = version.upgrade() {
                    r.set_subtitle(&format!(
                        "{}  ·  {}",
                        tr("Последняя проверка"),
                        date(&s["checked"])
                    ));
                }
            }
            gtk::glib::timeout_future(std::time::Duration::from_secs(2)).await;
        }
    });
    let owner = state.clone();
    let dialog = d.downgrade();
    let host = window.downgrade();
    save.connect_clicked(move |_| {
        let Some(dialog) = dialog.upgrade() else {
            return;
        };
        let settings = Preferences {
            system_language: locale.selected() == 0,
            english: if locale.selected() == 0 {
                system_english()
            } else {
                locale.selected() == 2
            },
            theme: theme.selected() as u8,
            usage: usage.is_active(),
            diagnostics: diagnostics.is_active(),
            masked: masked.is_active(),
            follow: follow.is_active(),
            speakers: speakers.is_active(),
            updates: updates.is_active(),
            notifications: notifications.is_active(),
            captions: captions.is_active(),
            speed: SPEEDS[speed.selected() as usize],
            ..read(&owner)
        };
        if zvuk_core::desktop::run(&owner.storage, "configure", json!({"settings":settings}))
            .is_ok()
        {
            let prior = english();
            apply(&settings);
            dialog.close();
            if prior != english() {
                for w in gtk::Window::list_toplevels() {
                    if w.is::<adw::ApplicationWindow>() {
                        relabel(&w);
                    }
                }
                if let Some(window) = host.upgrade() {
                    window.set_title(Some(tr("Звукопись")));
                }
            }
            changed();
        } else {
            let msg = adw::AlertDialog::new(Some(tr("Не удалось сохранить настройки")), None);
            msg.add_response("ok", "OK");
            msg.present(dialog.root().as_ref());
        }
    });
    d.present(Some(window));
}
#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn all_player_rates_roundtrip_and_invalid_rates_fall_back_to_one() {
        for speed in [0.5, 0.75, 1., 1.25, 1.5, 2.] {
            assert_eq!(SPEEDS[speed_index(speed) as usize], speed);
        }
        assert_eq!(SPEEDS[speed_index(f64::NAN) as usize], 1.);
        assert_eq!(SPEEDS[speed_index(0.) as usize], 1.);
    }
}
