use crate::tools;
use gtk::{gio, glib};
use serde_json::{Value, json};
use std::cell::RefCell;
use std::collections::VecDeque;
use std::path::{Path, PathBuf};
use std::rc::Rc;
use uuid::Uuid;
use zvuk_core::{Recording, SpeechModel, Storage, asr};

fn progress_path(root: &Path, id: Uuid) -> PathBuf {
    root.join("Progress")
        .join(format!("{}.json", id.to_string().to_uppercase()))
}

fn begin_progress(root: &Path, id: Uuid) -> std::io::Result<()> {
    use std::io::Write;
    let dir = root.join("Progress");
    std::fs::create_dir_all(&dir)?;
    if !dir.symlink_metadata()?.is_dir() {
        return Err(std::io::Error::other("progress"));
    }
    let mut tmp = tempfile::NamedTempFile::new_in(&dir)?;
    tmp.write_all(br#"{"fraction":0.0}"#)?;
    tmp.persist(progress_path(root, id))?;
    Ok(())
}

fn percentage(root: &Path, id: Uuid) -> Option<u8> {
    let path = progress_path(root, id);
    let m = path.symlink_metadata().ok()?;
    if !m.is_file() || m.len() > 2048 {
        return None;
    }
    let json: Value = serde_json::from_slice(&std::fs::read(&path).ok()?).ok()?;
    json["fraction"]
        .as_f64()
        .filter(|v| (0.0..=1.0).contains(v))
        .map(|v| (v * 100.).floor() as u8)
}

pub struct JobResult {
    pub id: Uuid,
    pub result: Result<asr::ProcessedFile, String>,
    pub speaker_error: Option<String>,
}

struct Running {
    id: Uuid,
    process: Option<gio::Subprocess>,
    cancelled: bool,
}

pub struct JobQueue {
    root: PathBuf,
    waiting: RefCell<VecDeque<Recording>>,
    running: RefCell<Option<Running>>,
    finished: RefCell<Vec<JobResult>>,
}

impl JobQueue {
    pub fn with_storage(storage: &Storage) -> Rc<Self> {
        Rc::new(Self {
            root: storage.root().to_owned(),
            waiting: RefCell::default(),
            running: RefCell::default(),
            finished: RefCell::default(),
        })
    }

    pub fn progress(&self) -> Option<(Uuid, u8)> {
        let id = self.active()?;
        Some((id, percentage(&self.root, id)?))
    }
    fn clear_progress(&self, id: Uuid) {
        if self
            .root
            .join("Progress")
            .symlink_metadata()
            .is_ok_and(|m| m.is_dir())
        {
            let _ = std::fs::remove_file(progress_path(&self.root, id));
        }
    }

    pub fn active(&self) -> Option<Uuid> {
        self.running
            .borrow()
            .as_ref()
            .filter(|job| !job.cancelled)
            .map(|job| job.id)
    }

    pub fn enqueue(self: &Rc<Self>, record: &Recording) -> Result<(), String> {
        if self.active() == Some(record.id)
            || self.waiting.borrow().iter().any(|r| r.id == record.id)
        {
            return Err("Запись уже в очереди.".into());
        }
        let mut job = record.clone();
        // Do not copy assistant conversations or minutes into the speech worker.
        job.chat = None;
        job.minutes = None;
        self.waiting.borrow_mut().push_back(job);
        self.pump();
        Ok(())
    }

    pub fn cancel(&self, id: Uuid) {
        self.waiting.borrow_mut().retain(|job| job.id != id);
        self.finished.borrow_mut().retain(|job| job.id != id);
        if let Some(job) = self
            .running
            .borrow_mut()
            .as_mut()
            .filter(|job| job.id == id)
        {
            job.cancelled = true;
            self.clear_progress(id);
            if let Some(process) = job.process.take() {
                tools::stop_worker(&process);
            }
        }
    }

    pub fn shutdown(&self) {
        self.waiting.borrow_mut().clear();
        if let Some(id) = self.active() {
            self.cancel(id);
        }
    }

    fn pump(self: &Rc<Self>) {
        if self.running.borrow().is_some() {
            return;
        }
        let Some(record) = self.waiting.borrow_mut().pop_front() else {
            return;
        };
        let id = record.id;
        let _ = begin_progress(&self.root, id);
        self.running.replace(Some(Running {
            id,
            process: None,
            cancelled: false,
        }));
        let jobs = self.clone();
        glib::spawn_future_local(async move {
            let mut speaker_error = None;
            let result = jobs.recognize(record, &mut speaker_error).await;
            jobs.clear_progress(id);
            let current = jobs.running.take();
            if current.is_some_and(|job| job.id == id && !job.cancelled) {
                jobs.finished.borrow_mut().push(JobResult {
                    id,
                    result,
                    speaker_error,
                });
            }
            // Wait for the old process to exit before reusing its media folder,
            // including when a cancelled item was immediately queued again.
            jobs.pump();
        });
    }

    async fn worker(&self, request: Value) -> Result<Value, String> {
        let (process, temp) = tools::launch_worker(&self.root)?;
        {
            let mut running = self.running.borrow_mut();
            if let Some(job) = running.as_mut().filter(|j| !j.cancelled) {
                job.process = Some(process.clone());
            } else {
                tools::stop_worker(&process);
                return Err("Отменено".into());
            }
        }
        let bytes = glib::Bytes::from_owned(request.to_string().into_bytes());
        let reply = process.communicate_future(Some(&bytes)).await;
        drop(temp);
        if let Some(job) = self.running.borrow_mut().as_mut() {
            job.process = None;
        }
        let out = reply.ok().and_then(|(stdout, _)| stdout);
        gio::spawn_blocking(move || tools::worker_reply(out))
            .await
            .map_err(|_| "Ошибка обработки.")?
    }

    async fn recognize(
        &self,
        mut r: Recording,
        speaker_error: &mut Option<String>,
    ) -> Result<asr::ProcessedFile, String> {
        if self.active() != Some(r.id) {
            return Err("Отменено".into());
        }
        let data = self
            .worker(json!({"action":"recognize","record":r}))
            .await?;
        let mut file: asr::ProcessedFile =
            gio::spawn_blocking(move || serde_json::from_value(data))
                .await
                .map_err(|_| "Ошибка обработки.")?
                .map_err(|_| "Неверный ответ.")?;
        if r.diarize && self.active() == Some(r.id) {
            r.media = Some(file.media.clone());
            r.transcript = std::mem::take(&mut file.transcript);
            let result = self
                .worker(json!({"action":"import_voices","record":r}))
                .await
                .and_then(|v| serde_json::from_value(v).map_err(|_| "Неверный ответ.".to_owned()));
            file.transcript = match result {
                Ok(t) => t,
                Err(e) => {
                    *speaker_error = Some(e);
                    r.transcript
                }
            };
        }
        file.peaks.clear();
        Ok(file)
    }

    pub fn drain(&self) -> Vec<JobResult> {
        self.finished.take()
    }
}
pub fn model_path(model: SpeechModel, storage: &Storage) -> Result<PathBuf, String> {
    let filename = model.filename().ok_or_else(|| {
        format!(
            "Модель {} не предназначена для распознавания.",
            model.title()
        )
    })?;
    let path = storage.models().join(filename);
    if path.is_file() {
        Ok(path)
    } else {
        Err(format!("В разделе «Модели» установите {}.", model.title()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn progress_is_scoped_to_one_record_and_invalid_files_are_ignored() {
        let folder = tempfile::tempdir().unwrap();
        let jobs = JobQueue::with_storage(&Storage::new(folder.path()));
        let id = Uuid::new_v4();
        let other = Uuid::new_v4();
        for uid in [id, other] {
            begin_progress(&jobs.root, uid).unwrap();
        }
        jobs.running.replace(Some(Running {
            id,
            process: None,
            cancelled: false,
        }));
        assert_eq!(jobs.progress(), Some((id, 0)));
        let path = progress_path(&jobs.root, id);
        for n in [0.12, 0.45, 1.0, 2.0] {
            std::fs::write(&path, json!({"fraction":n}).to_string()).unwrap();
            assert_eq!(jobs.progress(), (n <= 1.).then_some((id, (n * 100.) as u8)));
        }
        jobs.cancel(id);
        assert!(!path.exists());
        assert_eq!(percentage(&jobs.root, other), Some(0));
    }

    #[test]
    fn stopping_one_job_never_cancels_or_reorders_others() {
        let dir = tempfile::tempdir().unwrap();
        let queue = JobQueue::with_storage(&Storage::new(dir.path()));
        let active = Uuid::new_v4();
        queue.running.replace(Some(Running {
            id: active,
            process: None,
            cancelled: false,
        }));
        let jobs = ["a", "b", "c"].map(|name| Recording::new(PathBuf::from(name)));
        for r in &jobs {
            queue.enqueue(r).unwrap();
        }
        queue.cancel(jobs[1].id);
        assert_eq!(queue.active(), Some(active));
        queue.cancel(active);
        assert_eq!(queue.active(), None);
        assert!(queue.running.borrow().as_ref().unwrap().cancelled);
        assert_eq!(
            queue
                .waiting
                .borrow()
                .iter()
                .map(|r| r.id)
                .collect::<Vec<_>>(),
            vec![jobs[0].id, jobs[2].id]
        );
        for r in &jobs {
            queue.finished.borrow_mut().push(JobResult {
                id: r.id,
                result: Err("old".into()),
                speaker_error: None,
            });
        }
        queue.cancel(jobs[0].id);
        assert_eq!(
            queue.drain().iter().map(|r| r.id).collect::<Vec<_>>(),
            vec![jobs[1].id, jobs[2].id]
        );
    }

    #[test]
    fn missing_model_has_a_localized_recovery() {
        let dir = tempfile::tempdir().unwrap();
        let error = model_path(SpeechModel::GigaAm4, &Storage::new(dir.path())).unwrap_err();
        assert!(error.contains("GigaAM v4"));
        assert!(error.contains("Модели"));
    }
}
