use super::*;
use crate::tools::sibling;
use serde_json::json;
use zvuk_core::capture;

impl LibraryController {
    pub(super) fn present_recording(&self) {
        if let Some(pipe) = self.recording_controls.borrow().as_ref() {
            // P presents the controls. Only a confirmed quit sends F.
            pipe.write_all_async(
                b"P",
                glib::Priority::DEFAULT,
                None::<&gio::Cancellable>,
                |_| {},
            );
        }
    }

    pub(super) fn start_recording(self: &Rc<Self>, button: &gtk::Button) {
        if self.recovering.get() {
            return;
        }
        if self.recording.replace(true) {
            self.present_recording();
            return;
        }
        let project = match self.destination.get() {
            Destination::Project(id) => Some(id),
            _ => None,
        };
        let model = self
            .state
            .library
            .borrow()
            .selected_model
            .unwrap_or(SpeechModel::GigaAm4);
        let prefs = preferences::read(&self.state);
        let input = json!({
            "model": model,
            "hasModel": crate::jobs::model_path(model, &self.state.storage).is_ok(),
            "hasVoices": zvuk_core::speakers::verified(&self.state.storage),
            "language": if model == SpeechModel::GigaAm3 { "ru" } else { "" },
            "project": project,
            "projects": self.state.library.borrow().projects.iter().map(|p|json!({"id":p.id,"name":p.name})).collect::<Vec<_>>(),
            "english": preferences::english(),
            "guardPlayback":true,
            "voices": prefs.speakers,
            "theme": prefs.theme,
        });
        let launcher = gio::SubprocessLauncher::new(
            gio::SubprocessFlags::STDIN_PIPE
                | gio::SubprocessFlags::STDOUT_PIPE
                | gio::SubprocessFlags::STDERR_SILENCE,
        );
        launcher.setenv("ZVUKOPIS_LIBRARY", self.state.storage.root(), true);
        launcher.setenv("ZVUKOPIS_WORKER", sibling("zvuk-worker"), true);
        let process = tray::launch(&launcher);
        let Ok(process) = process else {
            self.recording.set(false);
            self.show_error("Не удалось открыть окно записи.");
            return;
        };
        self.stop_tray();
        self.listen_commands(&process, false);
        let weak = Rc::downgrade(self);
        let button = button.clone();
        let original = button.child();
        button.set_label(tr("Управление записью"));
        let pipe = process.stdin_pipe().expect("launcher requested STDIN_PIPE");
        pipe.write_all_async(
            format!("{input}\n").into_bytes(),
            glib::Priority::DEFAULT,
            None::<&gio::Cancellable>,
            |_| {},
        );
        self.recording_controls.replace(Some(pipe));
        let child = process.clone();
        process.wait_check_async(None::<&gio::Cancellable>, move |reply| {
            if let Some(c) = weak.upgrade() {
                button.set_child(original.as_ref());
                c.recording_controls.replace(None);
                c.recording.set(false);
                c.guard_playback(false);
                c.start_tray();
                if reply.is_err() {
                    c.pending_exit.set(false);
                    // capture.py reports the reason for an automatic stop after
                    // flushing the writer. Recovery must run for every exit.
                    let status = child.has_exited().then(|| child.exit_status());
                    c.show_error(tr(match status {
                        Some(20) => "Место на диске заканчивается. Запись остановлена для сохранения встречи.",
                        Some(21) => "Не удалось записать данные на диск. Проверьте накопитель и свободное место.",
                        Some(22) => "Связь с источником потеряна. Запись остановлена для восстановления встречи.",
                        _ => "Проверьте доступность GTK, PipeWire и GStreamer.",
                    }));
                }
                c.recover_meetings();
            }
        });
    }

    pub(super) fn recover_meetings(self: &Rc<Self>) {
        if !self.state.can_save() || self.recording.get() || self.recovering.replace(true) {
            return;
        }
        let storage = self.state.storage.clone();
        let snapshot = self.state.library.borrow().clone();
        let owner = self.clone();
        glib::spawn_future_local(async move {
            let result = gio::spawn_blocking(move || {
                let mut restored = Vec::new();
                let mut failed = 0;
                for id in capture::pending(&storage)? {
                    if snapshot.recordings.iter().any(|r| r.id == id) {
                        if capture::acknowledge(&storage, id).is_err() {
                            failed += 1;
                        }
                        continue;
                    }
                    match capture::finish(&storage, id) {
                        Ok(r) => restored.push(r),
                        Err(_) => failed += 1,
                    }
                }
                Ok::<_, zvuk_core::CoreError>((restored, failed))
            })
            .await;
            let quit = owner.pending_exit.replace(false);
            let Ok(Ok((restored, failed))) = result else {
                owner.recovering.set(false);
                owner.show_error("Не удалось проверить незавершённые записи.");
                return;
            };
            if failed > 0 {
                owner.show_error("Не все записи удалось проверить. Исходные данные сохранены для восстановления.");
            }
            let quit = quit && failed == 0;
            if restored.is_empty() {
                owner.recovering.set(false);
                if quit {
                    owner.exit_app()
                }
                return;
            }
            while owner.state.saving.get() {
                glib::timeout_future(std::time::Duration::from_millis(100)).await;
            }
            let controller = owner.clone();
            owner.state.commit(
                move |lib| {
                    let mut ids = Vec::new();
                    for mut r in restored {
                        if lib.recordings.iter().any(|old| old.id == r.id) {
                            continue;
                        }
                        if !lib.projects.iter().any(|p| Some(p.id) == r.project_id) {
                            r.project_id = None;
                        }
                        ids.push(r.id);
                        lib.recordings.push(r);
                    }
                    lib.initialized = true;
                    Ok(ids)
                },
                move |result| {
                    let Ok(ids) = result else {
                        controller.recovering.set(false);
                        controller.show_error("Не удалось сохранить встречу. Она будет восстановлена при следующем запуске.");
                        return;
                    };
                    for _ in &ids {
                        preferences::metric(&controller.state, "recording", true, None);
                    }
                    for r in &controller.state.library.borrow().recordings {
                        if ids.contains(&r.id)
                            && r.status == Stage::Queued
                            && let Err(e) = controller.state.jobs.enqueue(r)
                        {
                            controller.show_error(&e);
                        }
                    }
                    let path = controller.state.storage.root().to_owned();
                    controller.refresh();
                    glib::spawn_future_local(async move {
                        let ok = gio::spawn_blocking(move || {
                            let storage = zvuk_core::Storage::new(&path);
                            ids.into_iter().try_for_each(|id| capture::acknowledge(&storage, id))
                        }).await;
                        controller.recovering.set(false);
                        if !matches!(ok, Ok(Ok(()))) {
                            controller.show_error(tr("Встреча сохранена. Не удалось завершить очистку исходных файлов."));
                        } else if quit {
                            controller.exit_app()
                        }
                    });
                },
            );
        });
    }
}
