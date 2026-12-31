use super::*;
use crate::tools::sibling;

#[derive(Debug, PartialEq, Eq)]
enum LatestMeeting {
    ShowMain,
    OpenInMain(Uuid),
    OpenSeparate(Uuid),
}

fn latest_meeting(records: &[Recording], embedded: Option<Uuid>) -> LatestMeeting {
    let Some(meeting) = records
        .iter()
        .filter(|r| r.capture.is_some() && r.media.is_some())
        .max_by(|a, b| a.created.total_cmp(&b.created))
    else {
        return LatestMeeting::ShowMain;
    };
    // The main stack has a single editor slot. Don't replace a draft when
    // the user opens the latest meeting from another application.
    match embedded {
        Some(id) if id == meeting.id => LatestMeeting::ShowMain,
        Some(_) => LatestMeeting::OpenSeparate(meeting.id),
        None => LatestMeeting::OpenInMain(meeting.id),
    }
}

pub(super) fn launch(launcher: &gio::SubprocessLauncher) -> Result<gio::Subprocess, glib::Error> {
    let mut path = sibling("capture.py");
    if !path.is_file() {
        path = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../capture.py");
    }
    let mut python = sibling("python3.12");
    if !python.is_file() {
        python = "/usr/bin/python3".into();
    }
    launcher.spawn(&[python.as_os_str(), "-I".as_ref(), path.as_os_str()])
}

// The standard monitor portal has no per-window exclusion. Remove visible
// library/editor surfaces before acknowledging, restore even on recorder EOF.
#[derive(Default)]
struct HiddenWindows(Vec<glib::WeakRef<gtk::Window>>);

impl HiddenWindows {
    fn hide(&mut self, main: &adw::ApplicationWindow) {
        if let Some(app) = main.application() {
            for win in app.windows().into_iter().filter(|w| w.is_visible()) {
                self.0.push(win.downgrade());
                win.set_visible(false);
            }
        }
    }
    fn restore(&mut self) {
        for win in self.0.drain(..).filter_map(|weak| weak.upgrade()) {
            win.set_visible(true);
        }
    }
}
impl Drop for HiddenWindows {
    fn drop(&mut self) {
        self.restore();
    }
}

impl LibraryController {
    fn main_window(&self) -> Option<adw::ApplicationWindow> {
        self.pages.root().and_downcast()
    }

    pub(super) fn setup_tray(self: &Rc<Self>, window: &adw::ApplicationWindow) {
        let weak = Rc::downgrade(self);
        let keyboard = gtk::EventControllerKey::new();
        keyboard.set_propagation_phase(gtk::PropagationPhase::Capture);
        keyboard.connect_key_pressed(move |_, key, _, mods| {
            if mods.contains(gtk::gdk::ModifierType::CONTROL_MASK)
                && key.to_lower() == gtk::gdk::Key::q
                && let Some(owner) = weak.upgrade()
            {
                owner.exit_app();
                return glib::Propagation::Stop;
            }
            glib::Propagation::Proceed
        });
        window.add_controller(keyboard);
        self.start_tray();
    }

    pub(super) fn stop_tray(&self) {
        self.tray_available.set(false);
        if let Some(child) = self.tray_process.take()
            && let Some(input) = child.stdin_pipe()
        {
            input.close_async(glib::Priority::DEFAULT, None::<&gio::Cancellable>, |_| {});
        }
    }

    pub(super) fn start_tray(self: &Rc<Self>) {
        if self.tray_process.borrow().is_some() || self.recording.get() {
            return;
        }
        let launcher = gio::SubprocessLauncher::new(
            gio::SubprocessFlags::STDIN_PIPE
                | gio::SubprocessFlags::STDOUT_PIPE
                | gio::SubprocessFlags::STDERR_SILENCE,
        );
        let Ok(process) = launch(&launcher) else {
            return;
        };
        let input = serde_json::json!({"idle":true,"english":preferences::english()});
        process.stdin_pipe().unwrap().write_all_async(
            format!("{input}\n").into_bytes(),
            glib::Priority::DEFAULT,
            None::<&gio::Cancellable>,
            |_| {},
        );
        self.tray_process.replace(Some(process.clone()));
        self.listen_commands(&process, true);
    }

    pub(super) fn listen_commands(self: &Rc<Self>, process: &gio::Subprocess, idle: bool) {
        let child = process.clone();
        let weak = Rc::downgrade(self);
        let output = gio::DataInputStream::new(&child.stdout_pipe().unwrap());
        glib::spawn_future_local(async move {
            let mut hidden = HiddenWindows::default();
            loop {
                let line = output.read_line_future(glib::Priority::DEFAULT).await;
                let Some(c) = weak.upgrade() else { return };
                if idle && c.tray_process.borrow().as_ref() != Some(&child) {
                    return;
                }
                let Some(window) = c.main_window() else {
                    return;
                };
                let Ok(Some(line)) = line else {
                    if idle {
                        c.tray_process.take();
                        if c.tray_available.replace(false) && !window.is_visible() {
                            window.present()
                        }
                    }
                    return;
                };
                match line.as_ref() {
                    b"ready" if idle => c.tray_available.set(true),
                    b"absent" if idle => {
                        if c.tray_available.replace(false) && !window.is_visible() {
                            window.present()
                        }
                    }
                    b"open" if idle => window.present(),
                    b"latest" if idle => {
                        window.present();
                        let target = latest_meeting(
                            &c.state.library.borrow().recordings,
                            c.editor.borrow().as_ref().map(|editor| editor.id),
                        );
                        match target {
                            LatestMeeting::ShowMain => {}
                            LatestMeeting::OpenInMain(id) => c.open_record(id),
                            LatestMeeting::OpenSeparate(id) => c.open_window(id),
                        }
                    }
                    b"record" if idle => {
                        window.present();
                        if let Some(button) = c.recorder_button.upgrade()
                            && button.is_sensitive()
                        {
                            c.start_recording(&button)
                        }
                    }
                    b"guard" | b"display" | b"display-audio" if !idle => {
                        if line.as_ref() != b"display" {
                            c.guard_playback(true);
                        }
                        if line.as_ref() != b"guard" {
                            hidden.hide(&window);
                            glib::timeout_future(std::time::Duration::from_millis(180)).await;
                        }
                        if let Some(pipe) = child.stdin_pipe() {
                            pipe.write_all_async(
                                b"G",
                                glib::Priority::DEFAULT,
                                None::<&gio::Cancellable>,
                                |_| {},
                            );
                        }
                    }
                    b"release" if !idle => {
                        hidden.restore();
                        c.guard_playback(false);
                    }
                    b"quit" => {
                        window.present();
                        c.exit_app()
                    }
                    b"busy" if !idle => {
                        c.pending_exit.set(false);
                        c.present_recording()
                    }
                    _ => {}
                }
            }
        });
    }

    pub(super) fn exit_app(self: &Rc<Self>) {
        if let Some(w) = self.main_window() {
            self.tray_quit.set(true);
            w.close();
        }
    }

    pub(super) fn confirm_recording_exit(self: &Rc<Self>) {
        if self.pending_exit.get() || self.exit_prompt.replace(true) {
            return;
        }
        let dialog = adw::AlertDialog::new(
            Some(tr("Сохранить и выйти?")),
            Some(tr(
                "Активная запись будет завершена и добавлена в медиатеку.",
            )),
        );
        dialog.add_response("cancel", tr("Отмена"));
        dialog.add_response("save", tr("Сохранить и выйти"));
        dialog.set_close_response("cancel");
        dialog.set_response_appearance("save", adw::ResponseAppearance::Suggested);
        let owner = self.clone();
        dialog.connect_response(None, move |_, answer| {
            owner.exit_prompt.set(false);
            if answer != "save" {
                owner.present_recording();
                return;
            }
            if let Some(pipe) = owner.recording_controls.borrow().as_ref() {
                owner.pending_exit.set(true);
                let c = owner.clone();
                pipe.write_all_async(
                    b"F",
                    glib::Priority::DEFAULT,
                    None::<&gio::Cancellable>,
                    move |res| {
                        if res.is_err() {
                            c.pending_exit.set(false);
                        }
                    },
                );
            }
        });
        dialog.present(self.main_window().as_ref());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn meeting(created: f64) -> Recording {
        let mut r = Recording::new("meeting.mp4".into());
        let identity = zvuk_core::FileIdentity {
            volume: 1,
            inode: 2,
            size: 1024,
            modified: created,
            extra: Default::default(),
        };
        r.created = created;
        r.capture = Some(zvuk_core::MeetingSource::Display);
        r.media = Some(zvuk_core::MediaInfo {
            filename: "meeting.mp4".into(),
            video: true,
            duration: 10.,
            compressed: false,
            extra_tracks: false,
            original: identity.clone(),
            copy: identity,
            original_digest: "a".repeat(64),
            copy_digest: "a".repeat(64),
            standard_mp4: Some(true),
            extra: Default::default(),
        });
        r
    }

    #[test]
    fn latest_skips_imports_and_unsaved_captures() {
        let mut imported = meeting(30.);
        imported.capture = None;
        let mut pending = meeting(40.);
        pending.media = None;
        let mut records = vec![imported, pending];
        assert_eq!(latest_meeting(&records, None), LatestMeeting::ShowMain);
        let saved = meeting(20.);
        let id = saved.id;
        records.extend([saved, meeting(10.)]);
        assert_eq!(
            latest_meeting(&records, None),
            LatestMeeting::OpenInMain(id)
        );
    }

    #[test]
    fn latest_preserves_an_open_editor_and_does_not_duplicate_it() {
        let records = [meeting(20.), meeting(10.)];
        let id = records[0].id;
        assert_eq!(latest_meeting(&records, Some(id)), LatestMeeting::ShowMain);
        assert_eq!(
            latest_meeting(&records, Some(records[1].id)),
            LatestMeeting::OpenSeparate(id)
        );
    }
}
