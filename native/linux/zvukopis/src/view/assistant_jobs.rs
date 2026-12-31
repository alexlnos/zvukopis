use super::*;
use crate::tools;
use serde_json::Value;
use std::collections::HashSet;
use zvuk_core::{ChatExchange, Library, Transcript};

type Key = (Uuid, bool);
struct Pending {
    token: Uuid,
    worker: Option<gio::Subprocess>,
    started: std::time::Instant,
    progress: Value,
    summary: String,
}

#[derive(Default)]
pub(super) struct AssistantJobs {
    jobs: RefCell<HashMap<Key, Pending>>,
    unread: RefCell<HashSet<Key>>,
    errors: RefCell<HashMap<Key, String>>,
}
impl AssistantJobs {
    pub(super) fn in_queue(&self, id: Uuid) -> bool {
        [false, true]
            .into_iter()
            .any(|chat| self.running(id, chat) || self.errors.borrow().contains_key(&(id, chat)))
    }

    fn progress(&self, key: Key, token: Uuid, progress: Value) {
        if let Some(job) = self
            .jobs
            .borrow_mut()
            .get_mut(&key)
            .filter(|p| p.token == token)
        {
            if job.progress["part"] != progress["part"] {
                job.summary.clear();
            }
            if let Some(summary) = progress["summary"].as_str().filter(|s| !s.is_empty()) {
                job.summary = summary.to_owned();
            }
            job.progress = progress;
        }
    }

    pub(super) fn idle(&self) -> bool {
        self.jobs.borrow().is_empty()
    }
    pub(super) fn running(&self, id: Uuid, chat: bool) -> bool {
        self.jobs.borrow().contains_key(&(id, chat))
    }
    fn reserve(&self, key: Key) -> Option<Uuid> {
        let mut jobs = self.jobs.borrow_mut();
        if jobs.contains_key(&key) {
            return None;
        }
        self.errors.borrow_mut().remove(&key);
        let token = Uuid::new_v4();
        jobs.insert(
            key,
            Pending {
                token,
                worker: None,
                started: std::time::Instant::now(),
                progress: Value::Null,
                summary: String::new(),
            },
        );
        Some(token)
    }
    fn current(&self, key: Key, token: Uuid) -> bool {
        self.jobs
            .borrow()
            .get(&key)
            .is_some_and(|p| p.token == token)
    }
    fn cancel(&self, key: Key) {
        if let Some(job) = self.jobs.borrow_mut().remove(&key)
            && let Some(process) = job.worker
        {
            tools::stop_worker(&process);
        }
    }
    pub(super) fn clear(&self, id: Uuid) {
        for key in [(id, false), (id, true)] {
            self.cancel(key);
            self.unread.borrow_mut().remove(&key);
            self.errors.borrow_mut().remove(&key);
        }
    }
    pub(super) fn decorate(&self, cards: &mut [CardData]) {
        if self.idle() && self.unread.borrow().is_empty() && self.errors.borrow().is_empty() {
            return;
        }
        for c in cards {
            let message = match (self.running(c.id, false), self.running(c.id, true)) {
                (true, true) => "Готовятся протокол и ответ",
                (true, false) => "Составляется протокол…",
                (false, true) => "Помощник отвечает…",
                _ if self.errors.borrow().contains_key(&(c.id, false)) => {
                    "Не удалось составить протокол"
                }
                _ if self.errors.borrow().contains_key(&(c.id, true)) => {
                    "Не удалось получить ответ"
                }
                _ if self.unread.borrow().contains(&(c.id, false)) => "Протокол готов",
                _ if self.unread.borrow().contains(&(c.id, true)) => "Новый ответ в чате",
                _ => continue,
            };
            c.status = Some(tr(message).into());
        }
    }
}

fn problem(error: &str) -> String {
    let mut prefix = String::new();
    let mut suffix = String::new();
    let mut text = error;
    if let Some((parts, message)) = text.split_once(" · ")
        && let Some((current, total)) = parts.split_once('/')
        && current.parse::<usize>().is_ok()
        && total.parse::<usize>().is_ok()
    {
        prefix = format!("{parts} · ");
        text = message;
    }
    if let Some((message, seconds)) = text.rsplit_once(" (")
        && let Some(number) = seconds.strip_suffix(" с)")
        && number.parse::<u32>().is_ok()
    {
        let unit = if crate::preferences::english() {
            "s"
        } else {
            "с"
        };
        suffix = format!(" ({number} {unit})");
        text = message;
    }
    format!("{prefix}{}{suffix}", tr(text))
}

async fn read_worker(
    process: &gio::Subprocess,
    payload: Vec<u8>,
    mut progress: impl FnMut(Value),
) -> Result<Value, String> {
    const ERROR: &str = "Рабочий процесс завершился без результата.";
    let input = process.stdin_pipe().ok_or(ERROR)?;
    let output = gio::DataInputStream::new(&process.stdout_pipe().ok_or(ERROR)?);
    let priority = glib::Priority::DEFAULT;
    let (bytes, len, err) = input
        .write_all_future(payload, priority)
        .await
        .map_err(|_| ERROR)?;
    if err.is_some() || len != bytes.len() {
        return Err(ERROR.into());
    }
    input.close_future(priority).await.map_err(|_| ERROR)?;
    drop(bytes);
    let mut reply = None;
    while let Some(line) = output.read_line_future(priority).await.map_err(|_| ERROR)? {
        let mut obj: Value = serde_json::from_slice(&line).map_err(|_| ERROR)?;
        if obj["progress"].is_object() {
            progress(obj["progress"].take());
        } else if reply.is_none() {
            reply = Some(glib::Bytes::from_owned(line.to_vec()));
        } else {
            return Err(ERROR.into());
        }
    }
    process.wait_future().await.map_err(|_| ERROR)?;
    tools::worker_reply(reply)
}

fn apply_result(
    lib: &mut Library,
    (id, chat): Key,
    before: &Transcript,
    prior_chat: Option<&[ChatExchange]>,
    mut result: Value,
) -> Result<(), String> {
    let r = lib
        .recordings
        .iter_mut()
        .find(|r| {
            r.id == id
                && r.status == Stage::Ready
                && &r.transcript == before
                && (!chat || r.chat.as_deref() == prior_chat)
        })
        .ok_or("Расшифровка или история чата изменилась. Проверьте текст ещё раз.")?;
    if chat {
        let item = serde_json::from_value(result["chat"].take()).map_err(|_| "Неверный ответ.")?;
        r.chat.get_or_insert_with(Vec::new).push(item);
    } else {
        r.minutes =
            Some(serde_json::from_value(result["minutes"].take()).map_err(|_| "Неверный ответ.")?);
        r.minutes_stale = false;
        r.wants_minutes = false;
    }
    Ok(())
}

impl LibraryController {
    pub(crate) fn assistant_status(&self, id: Uuid, chat: bool) -> (bool, bool) {
        (
            self.assistant.running(id, chat),
            self.assistant.unread.borrow().contains(&(id, chat))
                || self.assistant.errors.borrow().contains_key(&(id, chat)),
        )
    }

    pub(crate) fn assistant_problem(&self, id: Uuid, chat: bool) -> Option<String> {
        self.assistant
            .errors
            .borrow()
            .get(&(id, chat))
            .map(|e| problem(e))
    }

    pub(crate) fn show_assistant_progress(
        self: &Rc<Self>,
        id: Uuid,
        chat: bool,
        parent: &impl IsA<gtk::Widget>,
    ) {
        let key = (id, chat);
        let Some(token) = self.assistant.jobs.borrow().get(&key).map(|p| p.token) else {
            return;
        };
        let title = tr(if chat {
            "Чат по записи"
        } else {
            "Протокол встречи"
        });
        let dialog = adw::AlertDialog::new(Some(title), None);
        dialog.add_response("stop", tr("Остановить"));
        dialog.add_response("close", tr("Закрыть"));
        dialog.set_close_response("close");
        let bar = gtk::ProgressBar::new();
        let summary = gtk::Label::builder()
            .wrap(true)
            .xalign(0.)
            .selectable(true)
            .max_width_chars(46)
            .build();
        let scroll = gtk::ScrolledWindow::builder()
            .child(&summary)
            .propagate_natural_height(true)
            .max_content_height(160)
            .hscrollbar_policy(gtk::PolicyType::Never)
            .build();
        let panel = gtk::Box::new(gtk::Orientation::Vertical, 10);
        panel.append(&bar);
        panel.append(&scroll);
        dialog.set_extra_child(Some(&panel));
        let weak = Rc::downgrade(self);
        dialog.connect_response(Some("stop"), move |_, _| {
            if let Some(owner) = weak.upgrade()
                && owner.assistant.current(key, token)
            {
                owner.stop_assistant(id, chat);
            }
        });
        let sheet = dialog.downgrade();
        let weak = Rc::downgrade(self);
        glib::timeout_add_local(std::time::Duration::from_millis(250), move || {
            let (Some(owner), Some(d)) = (weak.upgrade(), sheet.upgrade()) else {
                return glib::ControlFlow::Break;
            };
            let jobs = owner.assistant.jobs.borrow();
            let Some(p) = jobs.get(&key).filter(|p| p.token == token) else {
                drop(jobs);
                d.force_close();
                return glib::ControlFlow::Break;
            };
            let stage = tr(p.progress["stage"].as_str().unwrap_or("Ожидание ответа…"));
            let part = p.progress["part"].as_u64().unwrap_or_default();
            let total = p.progress["total"].as_u64().unwrap_or_default();
            if total > 1 {
                bar.set_fraction(part.saturating_sub(1) as f64 / total as f64)
            } else {
                bar.pulse();
            }
            let parts = if total > 0 {
                format!(" · {part}/{total}")
            } else {
                String::new()
            };
            let duration = zvuk_core::export::clock(p.started.elapsed().as_secs_f64(), false);
            d.set_body(&format!("{stage}{parts} · {duration}"));
            if summary.text() != p.summary {
                summary.set_text(&p.summary);
            }
            glib::ControlFlow::Continue
        });
        dialog.present(Some(parent));
    }

    fn notify_assistant(self: &Rc<Self>, id: Uuid) {
        if let Some(editor) = self.editor.borrow().as_ref().filter(|e| e.id == id) {
            editor.refresh_assistant();
        }
        if let Some(editor) = self.editors.borrow().get(&id) {
            editor.refresh_assistant();
        }
        self.refresh();
    }

    pub(crate) fn stop_assistant(self: &Rc<Self>, id: Uuid, chat: bool) {
        self.assistant.cancel((id, chat));
        self.notify_assistant(id);
    }

    pub(crate) fn mark_read(self: &Rc<Self>, id: Uuid, chat: bool) {
        let error = self
            .assistant
            .errors
            .borrow_mut()
            .remove(&(id, chat))
            .is_some();
        if self.assistant.unread.borrow_mut().remove(&(id, chat)) || error {
            self.notify_assistant(id);
        }
    }

    // Keep ownership on the library, not on a modal dialog or editor. A token
    // prevents late replies (including a secret-service prompt) from completing
    // a replacement job after the user cancels and immediately starts again.
    pub(crate) fn start_assistant(
        self: &Rc<Self>,
        id: Uuid,
        chat: bool,
        mut request: Value,
        credentials: impl FnOnce() -> Result<String, String> + Send + 'static,
    ) {
        let Some((before, prior_chat)) = self
            .state
            .library
            .borrow()
            .recordings
            .iter()
            .find(|r| r.id == id && r.status == Stage::Ready)
            .map(|r| {
                (
                    r.transcript.clone(),
                    if chat { r.chat.clone() } else { None },
                )
            })
        else {
            return;
        };
        let key = (id, chat);
        let Some(token) = self.assistant.reserve(key) else {
            return;
        };
        self.notify_assistant(id);
        let owner = self.clone();
        glib::spawn_future_local(async move {
            let response: Result<Value, String> = async {
                let access = gio::spawn_blocking(credentials)
                    .await
                    .map_err(|_| "Ошибка системного хранилища.")??;
                if !owner.assistant.current(key, token) {
                    return Err("Отменено".into());
                }
                request["key"] = Value::String(access);
                request["progress"] = Value::Bool(true);
                let payload = request.to_string().into_bytes();
                drop(request);
                let (process, temp) = tools::launch_worker(owner.state.storage.root())?;
                owner
                    .assistant
                    .jobs
                    .borrow_mut()
                    .get_mut(&key)
                    .unwrap()
                    .worker = Some(process.clone());
                let output = read_worker(&process, payload, |p| {
                    owner.assistant.progress(key, token, p)
                })
                .await;
                if output.is_err() && process.identifier().is_some() {
                    tools::stop_worker(&process);
                }
                drop(temp);
                if let Some(job) = owner
                    .assistant
                    .jobs
                    .borrow_mut()
                    .get_mut(&key)
                    .filter(|p| p.token == token)
                {
                    job.worker = None;
                }
                output
            }
            .await;
            while owner.assistant.current(key, token) && owner.state.saving.get() {
                glib::timeout_future(std::time::Duration::from_millis(50)).await;
            }
            if !owner.assistant.current(key, token) {
                return;
            }
            owner.assistant.jobs.borrow_mut().remove(&key);
            let result = match response {
                Ok(v) => v,
                Err(e) => {
                    owner.assistant.errors.borrow_mut().insert(key, e.clone());
                    owner.notify_assistant(id);
                    owner.show_error(&problem(&e));
                    return;
                }
            };
            let c = owner.clone();
            owner.state.commit(
                move |lib| apply_result(lib, key, &before, prior_chat.as_deref(), result),
                move |res| {
                    match res {
                        Ok(()) => {
                            c.assistant.unread.borrow_mut().insert(key);
                            preferences::notify(
                                &c.state,
                                if chat {
                                    "Ответ в чате готов."
                                } else {
                                    "Протокол готов."
                                },
                            );
                        }
                        Err(e) => {
                            c.assistant.errors.borrow_mut().insert(key, e.clone());
                            c.show_error(tr(&e));
                        }
                    }
                    c.notify_assistant(id);
                },
            );
        });
    }
}

impl LibraryController {
    pub(super) fn confirm_assistant_exit(self: &Rc<Self>) {
        let Some(window) = self.content.root().and_downcast::<gtk::Window>() else {
            return;
        };
        let confirm = adw::AlertDialog::new(
            Some(tr("Остановить запросы и выйти?")),
            Some(tr(
                "Помощник ещё работает. Если закрыть приложение, ответы не сохранятся.",
            )),
        );
        confirm.add_response("cancel", tr("Продолжить работу"));
        confirm.set_close_response("cancel");
        confirm.add_response("exit", tr("Остановить и выйти"));
        confirm.set_response_appearance("exit", adw::ResponseAppearance::Destructive);
        let owner = self.clone();
        let host = window.downgrade();
        confirm.connect_response(Some("exit"), move |_, _| {
            let keys: Vec<_> = owner.assistant.jobs.borrow().keys().copied().collect();
            for key in keys {
                owner.stop_assistant(key.0, key.1);
            }
            if let Some(w) = host.upgrade() {
                owner.tray_quit.set(true);
                w.close();
            }
        });
        confirm.present(Some(&window));
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn cancel_is_scoped_and_old_reply_cannot_replace_new_job() {
        let jobs = AssistantJobs::default();
        let id = Uuid::new_v4();
        let old = jobs.reserve((id, true)).unwrap();
        let minutes = jobs.reserve((id, false)).unwrap();
        let other = Uuid::new_v4();
        let parallel = jobs.reserve((other, true)).unwrap();
        assert!(jobs.reserve((id, true)).is_none());
        jobs.cancel((id, true));
        let fresh = jobs.reserve((id, true)).unwrap();
        assert!(!jobs.current((id, true), old));
        assert!(jobs.current((id, true), fresh));
        assert!(jobs.current((id, false), minutes));
        jobs.clear(id);
        assert!(jobs.current((other, true), parallel));
        jobs.clear(other);
        assert!(jobs.idle());
    }
    #[test]
    fn progress_and_errors_do_not_cross_records() {
        let jobs = AssistantJobs::default();
        let key = (Uuid::new_v4(), true);
        let token = jobs.reserve(key).unwrap();
        jobs.progress(key, token, serde_json::json!({"part":1,"summary":"first"}));
        assert_eq!(jobs.jobs.borrow()[&key].summary, "first");
        jobs.progress(key, token, serde_json::json!({"part":2}));
        assert_eq!(jobs.jobs.borrow()[&key].summary, "");
        jobs.cancel(key);
        jobs.errors.borrow_mut().insert(key, "retry".into());
        assert!(jobs.in_queue(key.0));
        assert!(!jobs.in_queue(Uuid::new_v4()));
        let fresh = jobs.reserve(key).unwrap();
        assert_ne!(token, fresh);
        jobs.progress(key, token, serde_json::json!({"summary":"late"}));
        assert_eq!(jobs.jobs.borrow()[&key].summary, "");
        assert!(jobs.errors.borrow().is_empty());
        jobs.clear(key.0);
        assert!(!jobs.in_queue(key.0));
    }

    #[test]
    fn read_progress_and_final_response_through_a_real_pipe() {
        let context = glib::MainContext::new();
        context
            .with_thread_default(|| {
                context.block_on(async {
                    let fake = r#"import json,sys
assert sys.stdin.read() == 'input'
print(json.dumps({"progress":{"part":2,"total":3,"summary":"test"}}))
print(json.dumps({"ok":True,"value":{"answer":"done"}}),end='')"#;
                    let proc = gio::Subprocess::newv(
                        &[
                            "/usr/bin/python3".as_ref(),
                            "-I".as_ref(),
                            "-c".as_ref(),
                            fake.as_ref(),
                        ],
                        gio::SubprocessFlags::STDIN_PIPE | gio::SubprocessFlags::STDOUT_PIPE,
                    )
                    .unwrap();
                    let mut parts = vec![];
                    let reply = read_worker(&proc, b"input".to_vec(), |p| parts.push(p))
                        .await
                        .unwrap();
                    assert_eq!(parts.len(), 1);
                    assert_eq!(parts[0]["summary"], "test");
                    assert_eq!(reply["answer"], "done");
                })
            })
            .unwrap();
    }

    #[test]
    fn stale_reply_cannot_replace_minutes_or_resurrect_removed_record() {
        let mut lib = Library::default();
        let mut r = Recording::new("fixture.mp4".into());
        r.status = Stage::Ready;
        let key = (r.id, false);
        let before = r.transcript.clone();
        let data = serde_json::json!({"minutes":{"summary":"done","decisions":[],"tasks":[]}});
        lib.recordings.push(r);
        apply_result(&mut lib, key, &before, None, data.clone()).unwrap();
        let removed_chat = apply_result(&mut lib, (key.0, true), &before, Some(&[]), Value::Null);
        assert!(removed_chat.unwrap_err().contains("история чата"));
        lib.recordings[0].status = Stage::Queued;
        assert!(apply_result(&mut lib, key, &before, None, data.clone()).is_err());
        lib.recordings[0].status = Stage::Ready;
        lib.recordings[0]
            .transcript
            .phrases
            .push(zvuk_core::Phrase::new(0., 1., 0, "new"));
        assert!(apply_result(&mut lib, key, &before, None, data.clone()).is_err());
        lib.recordings.clear();
        assert!(apply_result(&mut lib, key, &before, None, data).is_err());
    }
}
