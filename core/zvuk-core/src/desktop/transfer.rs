//! Download ownership belongs to a single worker. Other processes only change
//! the requested state. A crashed owner releases the lock, never a ready file.
use super::*;
use std::{
    fs::{self, File},
    path::PathBuf,
    thread::sleep,
    time::{Duration, SystemTime, UNIX_EPOCH},
};

pub(super) fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}
fn read(path: PathBuf) -> Value {
    fs::read(path)
        .ok()
        .and_then(|bytes| serde_json::from_slice(&bytes).ok())
        .unwrap_or(Value::Null)
}
fn lock(folder: &Path) -> Result<File> {
    storage::private_dir(folder)?;
    Ok(File::options()
        .create(true)
        .truncate(false)
        .read(true)
        .write(true)
        .open(folder.join(".transfer.lock"))?)
}
fn active(folder: &Path) -> Result<bool> {
    let file = lock(folder)?;
    match file.try_lock() {
        Ok(()) => Ok(false),
        Err(fs::TryLockError::WouldBlock) => Ok(true),
        Err(fs::TryLockError::Error(e)) => Err(e.into()),
    }
}
pub(super) fn status(store: &Storage) -> Result<Value> {
    let folder = store.root().join("Updates");
    let progress = read(folder.join("progress.json"));
    let downloading = active(&folder)? && progress["total"].as_u64().is_some_and(|n| n > 0);
    Ok(json!({
    "diagnostics":read(store.root().join("diagnostics-status.json")),
    "usage":read(store.root().join("usage-status.json")),
    "checked":read(folder.join("checked.json")),
    "downloading":downloading,
    "paused":downloading && read(folder.join("command.json"))=="pause",
    "received":if downloading {progress["received"].as_u64().unwrap_or(0)}else{0},
    "total":if downloading {progress["total"].as_u64().unwrap_or(0)}else{0}
    }))
}
pub(super) fn control(store: &Storage, input: &Value) -> Result<Value> {
    let folder = store.root().join("Updates");
    let cmd = input["command"]
        .as_str()
        .filter(|cmd| matches!(*cmd, "cancel" | "pause" | "resume"))
        .ok_or(CoreError::InvalidArgument("update command"))?;
    storage::private_dir(&folder)?;
    let _control = storage::exclusive_lock(&folder.join(".control.lock"))?;
    if !active(&folder)? || read(folder.join("command.json")) == "cancel" {
        return Err(CoreError::DownloadCancelled);
    }
    storage::private_json(&folder.join("command.json"), &cmd)?;
    Ok(json!(true))
}

pub(super) struct Transfer<'a> {
    folder: &'a Path,
    _lock: File,
}
impl Drop for Transfer<'_> {
    fn drop(&mut self) {
        let _ = fs::remove_file(self.folder.join("progress.json"));
        let _ = fs::remove_file(self.folder.join("command.json"));
    }
}
impl<'a> Transfer<'a> {
    pub(super) fn begin(folder: &'a Path) -> Result<Self> {
        let file = lock(folder)?;
        let _control = storage::exclusive_lock(&folder.join(".control.lock"))?;
        file.try_lock()
            .map_err(|_| CoreError::InvalidArgument("Уже идёт проверка обновлений."))?;
        let transfer = Self {
            folder,
            _lock: file,
        };
        storage::private_json(&folder.join("command.json"), &"resume")?;
        transfer.progress(0, 0)?;
        Ok(transfer)
    }
    fn progress(&self, received: u64, total: u64) -> Result<()> {
        storage::private_json(
            &self.folder.join("progress.json"),
            &json!({"received":received,"total":total}),
        )
    }
    pub(super) fn check(&self) -> Result<()> {
        if read(self.folder.join("command.json")) == "cancel" {
            Err(CoreError::DownloadCancelled)
        } else {
            Ok(())
        }
    }
    pub(super) fn fetch(&self, url: &str, path: &Path, total: u64) -> Result<()> {
        self.fetch_with(url, path, total, curl)
    }
    fn fetch_with(
        &self,
        url: &str,
        path: &Path,
        total: u64,
        make_command: impl Fn() -> Command,
    ) -> Result<()> {
        self.progress(0, total)?;
        let mut restarted = false;
        loop {
            self.check()?;
            if read(self.folder.join("command.json")) == "pause" {
                sleep(Duration::from_millis(160));
                continue;
            }
            let offset = path.metadata()?.len();
            if offset == total {
                return Ok(());
            }
            if offset > total {
                return Err(invalid());
            }
            let mut command = make_command();
            command.args([
                "--location",
                "--max-filesize",
                &total.to_string(),
                "--max-time",
                "1800",
            ]);
            if offset > 0 {
                command.args(["--continue-at", "-"]);
            }
            let mut child = command
                .arg("-o")
                .arg(path)
                .arg(url)
                .spawn()
                .map_err(|_| CoreError::DownloadFailed)?;
            let result = (|| -> Result<bool> {
                let mut last = offset;
                loop {
                    let command = read(self.folder.join("command.json"));
                    if command == "cancel" {
                        return Err(CoreError::DownloadCancelled);
                    }
                    if command == "pause" {
                        return Ok(false);
                    }
                    let received = path.metadata()?.len();
                    if received > total {
                        return Err(invalid());
                    }
                    if received != last {
                        self.progress(received, total)?;
                        last = received;
                    }
                    if let Some(exit) = child.try_wait()? {
                        if exit.success() {
                            return Ok(true);
                        }
                        // Servers without HTTP Range support must start at byte zero.
                        if offset > 0 && !restarted && exit.code() == Some(33) {
                            restarted = true;
                            File::options().write(true).open(path)?.set_len(0)?;
                            self.progress(0, total)?;
                            return Ok(false);
                        }
                        return Err(CoreError::DownloadFailed);
                    }
                    sleep(Duration::from_millis(180));
                }
            })();
            if !matches!(result, Ok(true)) {
                let _ = child.kill();
                let _ = child.wait();
            }
            if result? {
                return Ok(());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[cfg(unix)]
    #[test]
    fn active_download_keeps_bytes_when_paused_and_releases_lock_on_cancel() {
        use std::time::Instant;
        let tmp = tempfile::tempdir().unwrap();
        let s = Storage::new(tmp.path());
        let folder = s.root().join("Updates");
        storage::private_dir(&folder).unwrap();
        let wait_for = |predicate: &dyn Fn() -> bool| {
            let until = Instant::now() + Duration::from_secs(8);
            while !predicate() {
                assert!(Instant::now() < until, "timed out waiting for test writer");
                sleep(Duration::from_millis(20));
            }
        };
        for cancel in [false, true] {
            let writer_folder = folder.clone();
            let path = folder.join("staging");
            File::create(&path).unwrap();
            let destination = path.clone();
            let task = std::thread::spawn(move || {
                let t = Transfer::begin(&writer_folder).unwrap();
                t.fetch_with("stub", &destination, 32, || {
                    let mut shell = Command::new("/bin/sh");
                    shell
                        .arg("-c")
                        .arg(
                            r#"
                        resume=0
                        while test $# -gt 0; do
                            case "$1" in
                            --continue-at) resume=1 ;;
                            -o) shift; file=$1 ;;
                            esac
                            shift
                        done
                        if test "$resume" = 1; then
                            test "$(cat "$file")" = '1234567890123456' || exit 7
                            printf 'abcdefghijklmnop' >> "$file"
                        else
                            printf '1234567890123456' > "$file"
                            exec sleep 6
                        fi
                    "#,
                        )
                        .arg("stub");
                    shell
                })
            });
            wait_for(&|| status(&s).unwrap()["received"] == 16);
            control(&s, &json!({"command":"pause"})).unwrap();
            sleep(Duration::from_millis(480));
            assert_eq!(fs::read(&path).unwrap(), b"1234567890123456");
            assert!(status(&s).unwrap()["paused"] == true);
            control(&s, &json!({"command":if cancel {"cancel"} else {"resume"}})).unwrap();
            let result = task.join().unwrap();
            if cancel {
                assert!(matches!(result, Err(CoreError::DownloadCancelled)));
            } else {
                result.unwrap();
                assert_eq!(
                    fs::read(&path).unwrap(),
                    b"1234567890123456abcdefghijklmnop"
                );
            }
            assert_eq!(status(&s).unwrap()["downloading"], false);
        }
    }

    #[test]
    fn loopback_curl_resumes_restarts_or_cancels_a_real_http_transfer() {
        use std::io::{BufRead, BufReader, ErrorKind, Read};
        use std::net::{Ipv4Addr, TcpListener, TcpStream};
        use std::time::Instant;

        const LIMIT: Duration = Duration::from_secs(6);
        const FIRST: usize = 16_384;
        const SECOND: usize = 32_768;
        #[derive(PartialEq)]
        enum Case {
            Resume,
            IgnoreRange,
            Cancel,
        }

        fn wait_for(mut ready: impl FnMut() -> bool) {
            let end = Instant::now() + LIMIT;
            while !ready() {
                assert!(Instant::now() < end, "loopback transfer timed out");
                sleep(Duration::from_millis(15));
            }
        }

        // Only this test command can use HTTP. Ignore proxies and curlrc,
        // forbid redirects and bound an idle socket even if the server fails.
        fn local_curl() -> Command {
            #[cfg(windows)]
            let binary =
                PathBuf::from(std::env::var_os("SystemRoot").unwrap()).join("System32/curl.exe");
            #[cfg(not(windows))]
            let binary = "/usr/bin/curl";
            let mut cmd = Command::new(binary);
            cmd.args([
                "-q",
                "--noproxy",
                "*",
                "--proto",
                "=http",
                "--max-redirs",
                "0",
                "--silent",
                "--no-buffer",
                "--connect-timeout",
                "3",
                "--speed-limit",
                "1",
                "--speed-time",
                "8",
            ]);
            cmd
        }

        fn get(listener: &TcpListener, offset: Option<usize>) -> TcpStream {
            let mut accepted = None;
            wait_for(|| match listener.accept() {
                Ok((stream, peer)) => {
                    assert!(peer.ip().is_loopback());
                    accepted = Some(stream);
                    true
                }
                Err(e) if e.kind() == ErrorKind::WouldBlock => false,
                Err(e) => panic!("accept: {e}"),
            });
            let stream = accepted.unwrap();
            stream.set_nonblocking(false).unwrap();
            stream.set_read_timeout(Some(LIMIT)).unwrap();
            stream.set_write_timeout(Some(LIMIT)).unwrap();
            let mut lines = BufReader::new(&stream).lines().map(|line| line.unwrap());
            assert_eq!(lines.next().unwrap(), "GET /candidate HTTP/1.1");
            let ranges: Vec<_> = lines
                .take_while(|line| !line.is_empty())
                .filter_map(|line| {
                    line.to_ascii_lowercase()
                        .strip_prefix("range:")
                        .map(|s| s.trim().to_owned())
                })
                .collect();
            assert_eq!(ranges, offset.map(|n| format!("bytes={n}-")).as_slice());
            stream
        }

        fn header(stream: &mut TcpStream, total: usize, start: usize) {
            if start == 0 {
                write!(stream, "HTTP/1.1 200 OK\r\n").unwrap();
            } else {
                write!(
                    stream,
                    "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes {start}-{}/{total}\r\n",
                    total - 1
                )
                .unwrap();
            }
            write!(
                stream,
                "Content-Length: {}\r\nConnection: close\r\n\r\n",
                total - start
            )
            .unwrap();
        }

        fn disconnected(mut stream: TcpStream) {
            match stream.read(&mut [0]).map_err(|e| e.kind()) {
                Ok(0) | Err(ErrorKind::ConnectionReset | ErrorKind::ConnectionAborted) => {}
                other => panic!("expected curl to disconnect: {other:?}"),
            }
        }

        // On an assertion failure the scoped thread must not remain paused.
        struct CancelOnPanic<'a>(&'a Storage);
        impl Drop for CancelOnPanic<'_> {
            fn drop(&mut self) {
                if std::thread::panicking() {
                    let _ = control(self.0, &json!({"command":"cancel"}));
                }
            }
        }

        let bytes: Vec<u8> = (0..65_536).map(|i| (i % 251) as u8).collect();
        let total = bytes.len();
        for case in [Case::Resume, Case::IgnoreRange, Case::Cancel] {
            let tmp = tempfile::tempdir().unwrap();
            let store = Storage::new(tmp.path());
            let folder = store.root().join("Updates");
            let transfer = Transfer::begin(&folder).unwrap();
            let path = folder.join("staging");
            File::create(&path).unwrap();
            let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).unwrap();
            listener.set_nonblocking(true).unwrap();
            let url = format!("http://{}/candidate", listener.local_addr().unwrap());
            std::thread::scope(|scope| {
                let destination = &path;
                let task = scope.spawn(move || {
                    transfer.fetch_with(&url, destination, total as u64, local_curl)
                });
                let _guard = CancelOnPanic(&store);
                let mut first = get(&listener, None);
                header(&mut first, total, 0);
                first.write_all(&bytes[..FIRST]).unwrap();
                wait_for(|| status(&store).unwrap()["received"] == FIRST);
                control(&store, &json!({"command":"pause"})).unwrap();
                disconnected(first);
                assert_eq!(status(&store).unwrap()["paused"], true);
                assert_eq!(fs::read(&path).unwrap(), bytes[..FIRST]);

                control(&store, &json!({"command":"resume"})).unwrap();
                let mut resumed = get(&listener, Some(FIRST));
                if case == Case::IgnoreRange {
                    // A 200 response to Range makes curl reject the resume
                    // with exit 33, then the worker must retry without Range.
                    header(&mut resumed, total, 0);
                    let _ = resumed.write_all(&bytes);
                    drop(resumed);
                    let mut retry = get(&listener, None);
                    assert_eq!(fs::metadata(&path).unwrap().len(), 0);
                    header(&mut retry, total, 0);
                    retry.write_all(&bytes).unwrap();
                } else {
                    header(&mut resumed, total, FIRST);
                    if case == Case::Cancel {
                        resumed.write_all(&bytes[FIRST..SECOND]).unwrap();
                        wait_for(|| status(&store).unwrap()["received"] == SECOND);
                        control(&store, &json!({"command":"cancel"})).unwrap();
                        disconnected(resumed);
                    } else {
                        resumed.write_all(&bytes[FIRST..]).unwrap();
                    }
                }
                wait_for(|| task.is_finished());
                let result = task.join().unwrap();
                if case == Case::Cancel {
                    assert!(matches!(result, Err(CoreError::DownloadCancelled)));
                    assert_eq!(fs::read(&path).unwrap(), bytes[..SECOND]);
                } else {
                    result.unwrap();
                    assert_eq!(fs::read(&path).unwrap(), bytes);
                }
                assert!(!active(&folder).unwrap());
                assert!(!folder.join("progress.json").exists());
                assert!(!folder.join("command.json").exists());
            });
        }
    }

    #[test]
    fn pause_resume_cancel_and_crash_recovery() {
        let temp = tempfile::tempdir().unwrap();
        let s = Storage::new(temp.path());
        let folder = s.root().join("Updates");
        let t = Transfer::begin(&folder).unwrap();
        assert!(Transfer::begin(&folder).is_err());
        t.progress(20, 60).unwrap();
        for cmd in ["pause", "resume", "cancel"] {
            control(&s, &json!({"command":cmd})).unwrap();
            let state = status(&s).unwrap();
            assert_eq!(state["paused"], cmd == "pause");
            assert_eq!(state["received"], 20);
        }
        assert!(matches!(t.check(), Err(CoreError::DownloadCancelled)));
        assert!(control(&s, &json!({"command":"resume"})).is_err());
        drop(t);
        assert_eq!(status(&s).unwrap()["downloading"], false);
        Transfer::begin(&folder).unwrap().check().unwrap();
    }
}
