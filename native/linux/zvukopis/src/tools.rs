use crate::preferences::tr;
use adw::prelude::*;

// Local time per audio second. The initial estimate was measured on the
// two-speaker fixture. Learn only from completed jobs in this process.
thread_local! {static VOICE_RATE:Cell<Option<f64>>=const{Cell::new(None)};}

fn estimate(duration: f64, previous: Option<f64>) -> Option<f64> {
    (duration.is_finite() && duration > 0.).then(|| (duration * previous.unwrap_or(1.07)).max(1.))
}

fn update_rate(duration: f64, elapsed: f64) {
    if duration < 15. || elapsed <= 0. || !duration.is_finite() {
        return;
    }
    let pace = (elapsed / duration).clamp(0.001, 100.);
    VOICE_RATE.with(|rate| rate.set(Some(rate.get().map_or(pace, |old| (old + pace) / 2.))));
}
use gtk::{gio, glib};
use serde_json::Value;
use std::cell::Cell;
use std::path::Path;
use std::rc::Rc;

pub fn sibling(name: &str) -> std::path::PathBuf {
    std::env::current_exe()
        .expect("current executable")
        .with_file_name(name)
}

pub fn invoke(root: &Path, input: Value) -> Result<Value, String> {
    zvuk_core::studio::run(&zvuk_core::Storage::new(root), input).map_err(|e| e.to_string())
}

pub fn launch_worker(root: &Path) -> Result<(gio::Subprocess, tempfile::TempDir), String> {
    let launch = gio::SubprocessLauncher::new(
        gio::SubprocessFlags::STDIN_PIPE
            | gio::SubprocessFlags::STDOUT_PIPE
            | gio::SubprocessFlags::STDERR_SILENCE,
    );
    let temp = tempfile::tempdir().map_err(|_| "Не удалось создать временную папку.")?;
    launch.setenv("TMPDIR", temp.path(), true);
    launch.setenv("ZVUKOPIS_LIBRARY", root, true);
    // A new session keeps the worker and its decoder/CLI children separate from
    // the GTK process. Stopping a request also stops its child network transfer.
    let process = launch
        .spawn(&[
            "/usr/bin/setsid".as_ref(),
            sibling("zvuk-worker").as_os_str(),
        ])
        .map_err(|_| "Не найден рабочий процесс Звукописи.")?;
    Ok((process, temp))
}

pub fn stop_worker(process: &gio::Subprocess) {
    if let Some(pid) = process
        .identifier()
        .and_then(|s| s.parse::<u32>().ok())
        .filter(|id| *id > 1)
    {
        let _ = std::process::Command::new("/bin/kill")
            .args(["-KILL", "--", &format!("-{pid}")])
            .stderr(std::process::Stdio::null())
            .status();
    }
    process.force_exit();
}

pub fn worker_reply(stdout: Option<glib::Bytes>) -> Result<Value, String> {
    let result = stdout.and_then(|bytes| serde_json::from_slice::<Value>(&bytes).ok());
    match result {
        Some(mut r) if r["ok"] == true => Ok(r["value"].take()),
        Some(r) => Err(r["error"]
            .as_str()
            .unwrap_or("Ошибка обработки.")
            .to_owned()),
        None => Err("Рабочий процесс завершился без результата.".into()),
    }
}

/// Use a separate process for heavy analysis so that cancelling a long
/// recording also releases native inference memory and temporary PCM.
pub fn job(
    parent: &impl IsA<gtk::Widget>,
    root: &Path,
    title: &str,
    input: Value,
    done: impl FnOnce(Result<Value, String>) + 'static,
) {
    run_job(parent, root, title, input, None, done);
}

pub fn run_job(
    parent: &impl IsA<gtk::Widget>,
    root: &Path,
    title: &str,
    input: Value,
    voice_duration: Option<f64>,
    done: impl FnOnce(Result<Value, String>) + 'static,
) {
    let Some(window) = parent.root() else { return };
    let total = voice_duration.and_then(|duration| estimate(duration, VOICE_RATE.with(Cell::get)));
    let (process, temp) = match launch_worker(root) {
        Ok(value) => value,
        Err(error) => {
            done(Err(error));
            return;
        }
    };
    let dialog = adw::AlertDialog::new(Some(tr(title)), Some(tr("Выполняется…")));
    let bar = gtk::ProgressBar::new();
    dialog.set_extra_child(Some(&bar));
    dialog.add_response("cancel", tr("Остановить"));
    dialog.set_close_response("cancel");
    let stopped = Rc::new(Cell::new(false));
    let active = Rc::new(Cell::new(true));
    dialog.connect_response(None, {
        let process = process.clone();
        let stopped = stopped.clone();
        let active = active.clone();
        move |_, _| {
            if active.get() {
                stopped.set(true);
                stop_worker(&process);
            }
        }
    });
    dialog.present(Some(&window));
    let start = std::time::Instant::now();
    let timer = glib::timeout_add_local(std::time::Duration::from_millis(180), {
        let dialog = dialog.clone();
        move || {
            let elapsed = start.elapsed().as_secs_f64();
            let clock = |s: f64| zvuk_core::export::clock(s, false);
            let mut line = format!("{} {}", tr("Прошло"), clock(elapsed));
            match total {
                Some(t) if t > elapsed => {
                    bar.set_fraction((elapsed / t).min(0.99));
                    line.push_str(&format!(
                        "  ·  {} {}",
                        tr("Осталось примерно"),
                        clock((t - elapsed).ceil())
                    ));
                }
                _ => {
                    bar.pulse();
                    if total.is_some() {
                        line.push_str("  ·  ");
                        line.push_str(tr("Оценка превышена, анализ продолжается"));
                    }
                }
            }
            dialog.set_body(&line);
            glib::ControlFlow::Continue
        }
    });
    let payload = glib::Bytes::from_owned(input.to_string().into_bytes());
    process.communicate_async(Some(&payload), None::<&gio::Cancellable>, move |out| {
        drop(temp);
        timer.remove();
        active.set(false);
        dialog.force_close();
        if stopped.get() {
            return;
        }
        let reply = worker_reply(out.ok().and_then(|(stdout, _)| stdout));
        if reply.is_ok()
            && let Some(duration) = voice_duration
        {
            update_rate(duration, start.elapsed().as_secs_f64());
        }
        glib::idle_add_local_once(move || done(reply));
    });
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn learns_voice_analysis_rate_from_complete_samples() {
        assert_eq!(estimate(f64::NAN, None), None);
        assert_eq!(estimate(0., None), None);
        VOICE_RATE.with(|r| r.set(None));
        update_rate(5., 5.);
        assert_eq!(VOICE_RATE.with(Cell::get), None);
        update_rate(60., 30.);
        assert_eq!(estimate(240., VOICE_RATE.with(Cell::get)), Some(120.));
        update_rate(60., 60.);
        assert_eq!(estimate(240., VOICE_RATE.with(Cell::get)), Some(180.));
    }
}
