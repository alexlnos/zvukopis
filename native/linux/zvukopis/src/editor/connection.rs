use super::*;
use serde_json::Value;

fn secret(target: &str, key: &str, delete: bool) -> Result<String, String> {
    secret_via(Command::new("secret-tool"), target, key, delete)
}

fn secret_via(mut cmd: Command, target: &str, key: &str, delete: bool) -> Result<String, String> {
    if !delete
        && !key.is_empty()
        && (key.len() > 1024
            || !key
                .bytes()
                .all(|c| c.is_ascii_graphic() && !matches!(c, b'\\' | b'"')))
    {
        return Err("Проверьте ключ API.".into());
    }
    let provider = if target == "Claude Code" {
        "Anthropic API"
    } else {
        target
    };
    if delete {
        cmd.arg("clear");
    } else if key.is_empty() {
        cmd.arg("lookup");
    } else {
        cmd.args(["store", "--label=Звукопись"]);
    }
    let mut child = cmd
        .args(["application", "ru.zvukopis.linux", "provider", provider])
        .stdin(Stdio::piped())
        .stderr(Stdio::null())
        .stdout(Stdio::piped())
        .spawn()
        .map_err(|_| "Установите libsecret-tools или введите ключ для одного запроса.")?;
    if let Some(mut pipe) = child.stdin.take()
        && !delete
        && !key.is_empty()
    {
        pipe.write_all(key.as_bytes())
            .map_err(|_| "Не удалось сохранить ключ.")?;
    }
    let out = child
        .wait_with_output()
        .map_err(|_| "Хранилище ключей недоступно.")?;
    if !out.status.success() {
        return Err("Введите ключ или разблокируйте системное хранилище.".into());
    }
    if !key.is_empty() {
        return Ok(key.into());
    }
    Ok(String::from_utf8_lossy(&out.stdout).trim().to_string())
}

pub(super) fn credentials(target: &str, key: &str, save: bool) -> Result<String, String> {
    if target == "Codex CLI" {
        return Ok(String::new());
    }
    if !save && !key.is_empty() {
        return Ok(key.into());
    }
    secret(target, key, false)
}

fn label(level: &str) -> &'static str {
    tr(match level {
        "none" => "Без рассуждений",
        "minimal" => "Минимальный",
        "low" => "Низкий",
        "medium" => "Средний",
        "high" => "Высокий",
        "xhigh" => "Очень высокий",
        "max" => "Максимальный",
        "ultra" => "Ультра",
        "persistent" => "Длительный",
        _ => "Авто",
    })
}

fn select(field: &gtk::DropDown, values: &[&str], index: usize) {
    field.set_model(Some(&gtk::StringList::new(values)));
    field.set_selected(index as u32);
}

pub(super) struct Connection {
    pub panel: gtk::Box,
    options: RefCell<Vec<Value>>,
    state: Rc<AppState>,
    provider: gtk::DropDown,
    model: gtk::DropDown,
    effort: gtk::DropDown,
    custom: gtk::Entry,
    pub key: gtk::PasswordEntry,
    pub save: gtk::CheckButton,
    codex: gtk::Box,
    keys: gtk::Box,
    status: gtk::Label,
    changing: Cell<bool>,
    current: Cell<usize>,
    changed: RefCell<std::collections::BTreeSet<usize>>,
}

impl Connection {
    pub fn new(state: &Rc<AppState>, standalone: bool) -> Result<Rc<Self>, String> {
        let data = crate::tools::invoke(
            state.storage.root(),
            json!({"action":"assistant_preferences"}),
        )?;
        let options = data["options"]
            .as_array()
            .filter(|o| !o.is_empty())
            .ok_or("Проверьте настройки подключения.")?
            .clone();
        let current = options
            .iter()
            .position(|o| o["provider"] == data["provider"])
            .unwrap_or(0);
        let panel = gtk::Box::new(gtk::Orientation::Vertical, 8);
        let create = |title: &str| {
            let row = gtk::Box::new(gtk::Orientation::Horizontal, 10);
            let text = gtk::Label::new(Some(tr(title)));
            text.set_xalign(0.);
            text.set_hexpand(true);
            let dropdown = gtk::DropDown::from_strings(&[]);
            dropdown.set_tooltip_text(Some(tr(title)));
            row.append(&text);
            row.append(&dropdown);
            panel.append(&row);
            dropdown
        };
        let provider = create("Подключение");
        let names: Vec<_> = options
            .iter()
            .filter_map(|o| o["provider"].as_str())
            .collect();
        select(&provider, &names, current);
        let model = create("Модель");
        let custom = gtk::Entry::builder()
            .placeholder_text(tr("Название модели"))
            .max_length(100)
            .build();
        panel.append(&custom);
        let effort = create("Уровень рассуждения");
        let codex = gtk::Box::new(gtk::Orientation::Vertical, 6);
        let keys = gtk::Box::new(gtk::Orientation::Vertical, 6);
        let key = gtk::PasswordEntry::builder()
            .placeholder_text(tr("Ключ API или сохранённый ключ"))
            .build();
        let save = gtk::CheckButton::with_label(tr("Сохранить ключ в системном хранилище"));
        keys.append(&key);
        if !standalone {
            keys.append(&save)
        }
        panel.append(&keys);
        panel.append(&codex);
        let status = gtk::Label::builder()
            .xalign(0.)
            .wrap(true)
            .max_width_chars(48)
            .build();
        panel.append(&status);
        let obj = Rc::new(Self {
            panel,
            options: RefCell::new(options),
            state: state.clone(),
            provider,
            model,
            effort,
            custom,
            key,
            save,
            codex,
            keys,
            status,
            changing: Cell::new(false),
            current: Cell::new(current),
            changed: RefCell::default(),
        });
        let weak = Rc::downgrade(&obj);
        obj.provider.connect_selected_notify(move |p| {
            if let Some(o) = weak.upgrade()
                && !o.changing.get()
            {
                o.current.set(p.selected() as usize);
                o.key.set_text("");
                o.save.set_active(false);
                o.status.set_text("");
                o.sync();
            }
        });
        let weak = Rc::downgrade(&obj);
        obj.model.connect_selected_notify(move |_| {
            if let Some(o) = weak.upgrade()
                && !o.changing.get()
            {
                o.changing.set(true);
                o.custom.set_text("");
                o.levels("");
                o.changing.set(false);
                o.remember();
            }
        });
        let weak = Rc::downgrade(&obj);
        obj.effort.connect_selected_notify(move |_| {
            if let Some(o) = weak.upgrade() {
                o.remember()
            }
        });
        let weak = Rc::downgrade(&obj);
        obj.custom.connect_changed(move |_| {
            if let Some(o) = weak.upgrade() {
                o.remember()
            }
        });
        let key_buttons = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        obj.keys.append(&key_buttons);
        for (name, delete) in [("Сохранить ключ", false), ("Удалить ключ…", true)]
        {
            let button = gtk::Button::with_label(tr(name));
            let weak = Rc::downgrade(&obj);
            button.connect_clicked(move |_| {
                if let Some(o) = weak.upgrade() {
                    o.manage(delete);
                }
            });
            key_buttons.append(&button);
        }
        for (name, action, online) in [
            ("Войти в Codex…", "codex_login", true),
            ("Проверить вход", "codex_status", false),
            ("Встроенные модели Codex", "codex_models", false),
            ("Обновить список моделей", "codex_models", true),
        ] {
            let button = gtk::Button::with_label(tr(name));
            let weak = Rc::downgrade(&obj);
            button.connect_clicked(move |button| {
                let Some(o) = weak.upgrade() else { return };
                let owner = Rc::downgrade(&o);
                let title = if action == "codex_login" {
                    "Завершите вход в браузере…"
                } else {
                    name
                };
                crate::tools::job(
                    button,
                    o.state.storage.root(),
                    title,
                    json!({"action":action,"confirmed":online,"refresh":online}),
                    move |reply| {
                        if let Some(o) = owner.upgrade() {
                            match reply {
                                Err(e) => o.status.set_text(tr(&e)),
                                Ok(v) if action == "codex_models" => o.update_catalog(&v),
                                Ok(v) => o.status.set_text(tr(if v["signedIn"] == true {
                                    "Вход сохранён"
                                } else {
                                    "Нужен вход в Codex"
                                })),
                            }
                        }
                    },
                )
            });
            obj.codex.append(&button);
        }
        obj.sync();
        Ok(obj)
    }

    fn update_catalog(&self, source: &Value) {
        let mut options = self.options.borrow_mut();
        let opt = &mut options[self.current.get()];
        if opt["provider"] != "Codex CLI" {
            return;
        }
        let mut models = vec![opt["models"][0].clone()];
        models.extend(source["models"].as_array().into_iter().flatten().cloned());
        if !models.iter().any(|m| m["id"] == opt["model"])
            && let Some(saved) = opt["models"]
                .as_array()
                .and_then(|a| a.iter().find(|m| m["id"] == opt["model"]))
        {
            models.push(saved.clone());
        }
        opt["models"] = Value::Array(models);
        drop(options);
        self.sync();
        self.status.set_text(tr("Список моделей обновлён."));
    }

    fn manage(self: &Rc<Self>, delete: bool) {
        let owner = self.clone();
        let target = self.target();
        let key = if delete {
            String::new()
        } else {
            self.key.text().to_string()
        };
        if !delete && key.is_empty() {
            self.status.set_text(tr("Введите ключ API."));
            return;
        }
        glib::spawn_future_local(async move {
            if delete {
                let d = adw::AlertDialog::new(Some(tr("Удалить ключ?")), Some(&target));
                d.add_response("cancel", tr("Отмена"));
                d.set_close_response("cancel");
                d.add_response("delete", tr("Удалить ключ"));
                d.set_response_appearance("delete", adw::ResponseAppearance::Destructive);
                if d.choose_future(Some(&owner.panel)).await.as_str() != "delete" {
                    return;
                }
            }
            owner.panel.set_sensitive(false);
            let outcome = gio::spawn_blocking(move || secret(&target, &key, delete)).await;
            owner.panel.set_sensitive(true);
            match outcome {
                Ok(Ok(_)) => {
                    owner.key.set_text("");
                    owner.status.set_text(tr(if delete {
                        "Ключ удалён."
                    } else {
                        "Ключ сохранён."
                    }));
                }
                Ok(Err(e)) => owner.status.set_text(tr(&e)),
                Err(_) => owner.status.set_text(tr("Ошибка системного хранилища.")),
            }
        });
    }

    fn sync(&self) {
        self.changing.set(true);
        let rows = self.options.borrow();
        let current = &rows[self.current.get()];
        self.codex.set_visible(current["provider"] == "Codex CLI");
        self.keys.set_visible(current["provider"] != "Codex CLI");
        let Some(models) = current["models"].as_array() else {
            return;
        };
        let mut titles: Vec<_> = models
            .iter()
            .map(|m| tr(m["title"].as_str().unwrap_or("")))
            .collect();
        titles.push(tr("Другая модель…"));
        let index = models
            .iter()
            .position(|m| m["id"] == current["model"])
            .unwrap_or(models.len());
        select(&self.model, &titles, index);
        self.custom.set_text(if index == models.len() {
            current["model"].as_str().unwrap_or("")
        } else {
            ""
        });
        self.levels(current["effort"].as_str().unwrap_or(""));
        self.changing.set(false);
    }

    fn levels(&self, previous: &str) {
        let options = self.options.borrow();
        let model = &options[self.current.get()]["models"][self.model.selected() as usize];
        self.custom.set_visible(model.is_null());
        let mut values = vec![label("")];
        let mut selected = 0;
        for level in model["levels"].as_array().into_iter().flatten() {
            if level == previous {
                selected = values.len();
            }
            values.push(label(level.as_str().unwrap_or("")));
        }
        select(&self.effort, &values, selected);
        self.effort.set_sensitive(values.len() > 1);
    }

    fn remember(&self) {
        if self.changing.get() {
            return;
        }
        let i = self.current.get();
        let mut options = self.options.borrow_mut();
        let current = &mut options[i];
        let model = &current["models"][self.model.selected() as usize];
        let id = model["id"]
            .as_str()
            .map(str::to_owned)
            .unwrap_or_else(|| self.custom.text().trim().to_string());
        let effort = self
            .effort
            .selected()
            .checked_sub(1)
            .and_then(|j| model["levels"][j as usize].as_str())
            .unwrap_or("")
            .to_string();
        current["model"] = json!(id);
        current["effort"] = json!(effort);
        self.changed.borrow_mut().insert(i);
    }

    pub fn target(&self) -> String {
        self.options.borrow()[self.current.get()]["provider"]
            .as_str()
            .unwrap_or("")
            .to_string()
    }

    pub fn persist(&self) -> Result<(String, String), String> {
        self.remember();
        let i = self.current.get();
        let rows = self.options.borrow();
        for j in self
            .changed
            .borrow()
            .iter()
            .copied()
            .filter(|&v| v != i)
            .chain(std::iter::once(i))
        {
            let choice = &rows[j];
            crate::tools::invoke(
                self.state.storage.root(),
                json!({"action":"assistant_configure",
                "provider":choice["provider"],"model":choice["model"],"effort":choice["effort"]}),
            )?;
        }
        Ok((
            rows[i]["model"].as_str().unwrap_or("").to_owned(),
            rows[i]["effort"].as_str().unwrap_or("").to_owned(),
        ))
    }

    pub fn model_label(&self) -> String {
        let rows = self.options.borrow();
        let c = &rows[self.current.get()];
        let name = c["model"]
            .as_str()
            .filter(|m| !m.is_empty())
            .unwrap_or_else(|| tr("Авто"));
        format!("{} · {}", name, label(c["effort"].as_str().unwrap_or("")))
    }
}

pub(crate) fn assistant_connection(state: &Rc<AppState>, host: &impl IsA<gtk::Widget>) {
    let connection = match Connection::new(state, true) {
        Ok(c) => c,
        Err(e) => {
            let d = adw::AlertDialog::new(Some(tr(&e)), None);
            d.add_response("close", "OK");
            d.present(Some(host));
            return;
        }
    };
    let d = adw::Dialog::builder()
        .title(tr("Протокол и чат"))
        .content_width(486)
        .content_height(496)
        .build();
    let toolbar = adw::ToolbarView::new();
    let header = adw::HeaderBar::new();
    let save = gtk::Button::with_label(tr("Сохранить"));
    save.add_css_class("suggested-action");
    header.pack_end(&save);
    toolbar.add_top_bar(&header);
    let panel = &connection.panel;
    panel.set_margin_start(18);
    panel.set_margin_end(18);
    panel.set_margin_top(14);
    panel.set_margin_bottom(14);
    let scroll = gtk::ScrolledWindow::builder()
        .child(panel)
        .hscrollbar_policy(gtk::PolicyType::Never)
        .build();
    toolbar.set_content(Some(&scroll));
    d.set_child(Some(&toolbar));
    let weak = d.downgrade();
    save.connect_clicked(move |_| {
        if let Some(d) = weak.upgrade() {
            match connection.persist() {
                Ok(_) => {
                    d.close();
                }
                Err(e) => connection.status.set_text(tr(&e)),
            }
        }
    });
    d.present(Some(host));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn isolated_assistant_keystore_can_replace_and_delete() {
        let dir = tempfile::tempdir().unwrap();
        let fake = r#"import pathlib,sys
args = sys.argv[1:]
assert args[-4:-1] == ['application', 'ru.zvukopis.linux', 'provider']
assert args[-1] in ['Anthropic API', 'OpenAI API']
assert not any('fake-' in arg for arg in args)
vault = pathlib.Path.cwd() / args[-1]
if args[0]=='store':
    value=sys.stdin.read()
    assert value.startswith('fake-')
    vault.write_text(value)
elif args[0]=='clear':
    vault.unlink()
elif args[0]=='lookup':
    print(vault.read_text())
else:
    sys.exit(1)"#;
        let perform = |target, key, delete| {
            let mut cmd = Command::new("/usr/bin/python3");
            cmd.current_dir(dir.path()).args(["-I", "-c", fake]);
            secret_via(cmd, target, key, delete)
        };
        assert!(perform("Anthropic API", "", false).is_err());
        perform("Anthropic API", "fake-old", false).unwrap();
        perform("OpenAI API", "fake-other", false).unwrap();
        assert_eq!(perform("Claude Code", "", false).unwrap(), "fake-old");
        perform("Claude Code", "fake-new", false).unwrap();
        assert_eq!(perform("Anthropic API", "", false).unwrap(), "fake-new");
        assert!(perform("Claude Code", "injected\nline", false).is_err());
        perform("Claude Code", "", true).unwrap();
        assert!(perform("Anthropic API", "", false).is_err());
        assert_eq!(perform("OpenAI API", "", false).unwrap(), "fake-other");
    }

    #[test]
    #[ignore = "Needs a display, run in isolation with xvfb-run"]
    fn isolated_assistant_picker_round_trip() {
        adw::init().unwrap();
        let dir = tempfile::tempdir().unwrap();
        let storage = zvuk_core::Storage::new(dir.path());
        let state = Rc::new(AppState {
            jobs: crate::jobs::JobQueue::with_storage(&storage),
            storage,
            library: RefCell::default(),
            resources: dir.path().to_owned(),
            load_error: None,
            saving: Cell::new(false),
        });
        let ui = Connection::new(&state, false).unwrap();
        assert_eq!(ui.target(), "OpenAI API");
        ui.effort.set_selected(3);
        ui.key.set_text("fake-only");
        ui.provider.set_selected(2);
        assert_eq!(ui.target(), "Codex CLI");
        assert!(ui.key.text().is_empty());
        assert!(ui.codex.is_visible() && !ui.keys.is_visible());
        ui.update_catalog(&json!({"models":[{"id":"qa","title":"QA","levels":["high"]}]}));
        ui.model.set_selected(1);
        ui.effort.set_selected(1);
        assert_eq!(ui.persist().unwrap(), ("qa".into(), "high".into()));
        let saved = std::fs::read_to_string(dir.path().join("Assistant.json")).unwrap();
        assert!(!saved.contains("fake-only"));
        let ui = Connection::new(&state, true).unwrap();
        assert_eq!(ui.persist().unwrap(), ("qa".into(), "high".into()));
        ui.provider.set_selected(0);
        assert_eq!(
            ui.persist().unwrap(),
            ("gpt-5-mini".into(), "medium".into())
        );
        ui.provider.set_selected(3);
        assert!(ui.keys.is_visible());
        assert_eq!(
            credentials("Claude Code", "one-use", false).unwrap(),
            "one-use"
        );
        assert_eq!(credentials("Codex CLI", "never", false).unwrap(), "");
        ui.model.set_selected(3);
        ui.custom.set_text("custom-model");
        assert_eq!(ui.persist().unwrap(), ("custom-model".into(), "".into()));
    }
}
