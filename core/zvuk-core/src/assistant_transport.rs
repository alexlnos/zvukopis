//! Output is untrusted. Return only curated errors, final text, and public
//! summary events. Keep all controller traffic on stdin/stdout.
use super::*;
use std::io::{BufRead, BufReader, Read};
use std::path::PathBuf;
use std::sync::mpsc;
use std::time::{Duration, Instant};

const TIMEOUT: &str = "Время ожидания истекло. Проверьте соединение и повторите запрос.";
const OFFLINE: &str = "Нет связи с сервисом. Проверьте подключение к интернету.";
const REJECTED: &str = "Ключ API отклонён. Замените ключ в настройках подключения.";
const QUOTA: &str = "Исчерпан лимит API. Проверьте доступный баланс.";
const RATE: &str = "Превышен лимит запросов. Повторите позднее.";
const DENIED: &str = "Нет доступа к этой модели. Проверьте права и выбранную модель.";
pub(super) fn login_error() -> CoreError {
    error("Нужен вход в Codex. Нажмите «Войти в Codex» и завершите вход в браузере.")
}
fn error(text: &str) -> CoreError {
    CoreError::Assistant(text.to_owned())
}

fn classify(provider: Provider, code: u16, diagnostic: &str, retry: u32) -> CoreError {
    let data = diagnostic.to_ascii_lowercase();
    let has = |words: &[&str]| words.iter().any(|w| data.contains(w));
    if code == 401
        || has(&[
            "unauthorized",
            "invalid_api_key",
            "invalid api key",
            "authentication_error",
            "token_expired",
            "token expired",
            "not logged in",
            "please log in",
            "sign in again",
        ])
    {
        return if provider == Provider::Codex {
            login_error()
        } else {
            error(REJECTED)
        };
    }
    if code == 402
        || has(&[
            "insufficient_quota",
            "credit balance",
            "billing_hard_limit",
            "out of credits",
        ])
    {
        return error(QUOTA);
    }
    if code == 429
        || has(&[
            "rate_limit",
            "rate limit",
            "usage limit",
            "too many requests",
        ])
    {
        return if retry > 0 {
            error(&format!("{RATE} ({retry} с)"))
        } else {
            error(RATE)
        };
    }
    if matches!(code, 403 | 404) || has(&["model_not_found", "access denied", "permission_denied"])
    {
        return error(DENIED);
    }
    if matches!(code, 408 | 504) || has(&["timed out", "timeout"]) {
        return error(TIMEOUT);
    }
    if has(&[
        "could not resolve",
        "name resolution",
        "network is unreachable",
        "connection refused",
        "failed to connect",
        "network error",
        "dns error",
        "offline",
    ]) {
        return error(OFFLINE);
    }
    if code >= 500 {
        return error("Сервис временно недоступен. Повторите позднее.");
    }
    failed()
}

pub(super) struct Output {
    pub success: bool,
    pub stdout: Vec<u8>,
    diagnostic: String,
    code: i32,
}
impl Output {
    pub fn failure(&self, p: Provider) -> CoreError {
        let details = format!(
            "{} {}",
            self.diagnostic,
            String::from_utf8_lossy(&self.stdout)
        );
        classify(p, 0, &details, 0)
    }
}

fn cli(name: &str) -> Result<Command> {
    let mut paths = std::env::var_os("PATH")
        .as_deref()
        .map(std::env::split_paths)
        .into_iter()
        .flatten()
        .filter(|p| p.is_absolute())
        .collect::<Vec<_>>();
    #[cfg(unix)]
    if let Some(home) = std::env::var_os("HOME").map(PathBuf::from) {
        paths.extend([
            home.join(".local/bin"),
            home.join(".volta/bin"),
            home.join(".npm-global/bin"),
        ]);
        if let Ok(entries) = home.join(".nvm/versions/node").read_dir() {
            let mut bins = entries
                .flatten()
                .map(|p| p.path().join("bin"))
                .collect::<Vec<_>>();
            bins.sort();
            paths.extend(bins.into_iter().rev());
        }
    }
    #[cfg(windows)]
    {
        if let Some(root) = std::env::var_os("APPDATA") {
            paths.push(PathBuf::from(root).join("npm"));
        }
        if let Some(home) = std::env::var_os("USERPROFILE") {
            paths.push(PathBuf::from(home).join(".local/bin"));
        }
    }
    let exe = |name: &str| format!("{}{}", name, std::env::consts::EXE_SUFFIX);
    for dir in paths.iter().filter(|d| d.is_absolute()) {
        let path = dir.join(exe(name));
        if path.is_file() {
            let command = Command::new(path);
            #[cfg(unix)]
            let mut command = command;
            #[cfg(unix)]
            if let Ok(full) = std::env::join_paths(std::iter::once(dir).chain(&paths)) {
                command.env("PATH", full);
            }
            return Ok(command);
        }
        #[cfg(windows)]
        {
            // Prefer a native executable. Launch npm installs via node rather
            // than cmd.exe, so no shell parses arguments or user input.
            let script = dir.join(if name == "codex" {
                "node_modules/@openai/codex/bin/codex.js"
            } else {
                "node_modules/@anthropic-ai/claude-code/cli.js"
            });
            if script.is_file()
                && let Some(node) = paths
                    .iter()
                    .map(|d| d.join("node.exe"))
                    .find(|p| p.is_absolute() && p.is_file())
            {
                let mut command = Command::new(node);
                command.arg(script);
                return Ok(command);
            }
        }
    }
    Err(error(if name == "codex" {
        "Codex CLI не найден. Проверьте установку и доступ из приложения."
    } else {
        "Claude Code не найден. Проверьте установку и доступ из приложения."
    }))
}

// Drain all pipes concurrently. A hung process or an oversized response cannot
// indefinitely block a worker. Dropping the worker cancels the OS process tree.
fn run(
    mut cmd: Command,
    body: &str,
    timeout: Duration,
    mut line: impl FnMut(&[u8]),
) -> Result<Output> {
    let tmp = tempfile::tempdir()?;
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x08000000);
    }
    let mut child = cmd
        .current_dir(tmp.path())
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|_| failed())?;
    let mut input = child.stdin.take().unwrap();
    let stdout = child.stdout.take().unwrap();
    let stderr = child.stderr.take().unwrap();
    let bytes = body.as_bytes().to_vec();
    let writer = std::thread::spawn(move || input.write_all(&bytes));
    let (tx, rx) = mpsc::sync_channel(32);
    const LIMIT: usize = 16 * 1024 * 1024;
    for (err, stream) in [
        (false, Box::new(stdout) as Box<dyn Read + Send>),
        (true, Box::new(stderr)),
    ] {
        let tx = tx.clone();
        std::thread::spawn(move || {
            let mut reader = BufReader::new(stream.take((LIMIT + 1) as u64));
            loop {
                let mut data = vec![];
                match reader.read_until(b'\n', &mut data) {
                    Ok(0) | Err(_) => break,
                    _ => {
                        if tx.send((err, data)).is_err() {
                            break;
                        }
                    }
                }
            }
        });
    }
    drop(tx);
    let deadline = Instant::now() + timeout;
    let mut out = vec![];
    let mut diag = vec![];
    let abort = |child: &mut std::process::Child, why: CoreError| {
        let _ = child.kill();
        let _ = child.wait();
        why
    };
    loop {
        let now = Instant::now();
        if now >= deadline {
            return Err(abort(&mut child, error(TIMEOUT)));
        }
        match rx.recv_timeout(deadline - now) {
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
            Err(_) => return Err(abort(&mut child, error(TIMEOUT))),
            Ok((is_err, data)) => {
                if out.len() + diag.len() + data.len() > LIMIT {
                    return Err(abort(&mut child, invalid()));
                }
                if is_err {
                    diag.extend_from_slice(&data)
                } else {
                    line(&data);
                    out.extend_from_slice(&data)
                }
            }
        }
    }
    let status = loop {
        if let Some(s) = child.try_wait()? {
            break s;
        }
        if Instant::now() >= deadline {
            return Err(abort(&mut child, error(TIMEOUT)));
        }
        std::thread::sleep(Duration::from_millis(10));
    };
    Ok(Output {
        success: status.success() && matches!(writer.join(), Ok(Ok(()))),
        stdout: out,
        diagnostic: String::from_utf8_lossy(&diag[..diag.len().min(65536)]).into_owned(),
        code: status.code().unwrap_or(-1),
    })
}

pub(super) fn codex(args: &[&str], timeout: Duration) -> Result<Output> {
    let mut cmd = cli("codex")?;
    cmd.args(args);
    run(cmd, "", timeout, |_| {})
}

#[derive(Default)]
struct Events {
    summary: String,
    text: String,
    done: bool,
    failed: bool,
    status: u16,
    retry: u32,
    body: Vec<u8>,
}

impl Events {
    fn codex(&mut self, data: &[u8], show: &mut impl FnMut(&str, &str)) {
        let Ok(v) = serde_json::from_slice::<Value>(data) else {
            return;
        };
        match v["type"].as_str() {
            Some("turn.started") => show("Модель анализирует текст…", ""),
            Some("turn.failed" | "error") => self.failed = true,
            Some("item.completed") => {
                let Some(text) = v["item"]["text"].as_str() else {
                    return;
                };
                match v["item"]["type"].as_str() {
                    Some("reasoning") => show(
                        "Модель анализирует текст…",
                        &text.chars().take(1000).collect::<String>(),
                    ),
                    Some("agent_message") => {
                        self.text = text.to_owned();
                        self.done = true;
                    }
                    _ => {}
                }
            }
            _ => {}
        }
    }

    fn api(
        &mut self,
        open: bool,
        data: &[u8],
        show: &mut impl FnMut(&str, &str),
        header: &mut bool,
    ) {
        let line = String::from_utf8_lossy(data);
        if *header {
            if line.starts_with("HTTP/") {
                self.status = line
                    .split_whitespace()
                    .nth(1)
                    .and_then(|v| v.parse().ok())
                    .unwrap_or_default();
            } else if let Some((key, value)) = line.split_once(':')
                && key.eq_ignore_ascii_case("retry-after")
            {
                self.retry = value.trim().parse().unwrap_or_default();
            } else if line.trim().is_empty() && self.status >= 200 {
                *header = false;
            }
            return;
        }
        if !open || self.status != 200 {
            self.body.extend_from_slice(data);
            return;
        }
        let Some(row) = line.strip_prefix("data:") else {
            return;
        };
        let Ok(v) = serde_json::from_str::<Value>(row.trim()) else {
            return;
        };
        match v["type"].as_str() {
            Some("response.in_progress") => show("Модель анализирует текст…", ""),
            Some("response.reasoning_summary_text.delta") => {
                self.summary
                    .push_str(v["delta"].as_str().unwrap_or_default());
                if self.summary.len() > 1000 {
                    self.summary = self
                        .summary
                        .chars()
                        .rev()
                        .take(1000)
                        .collect::<String>()
                        .chars()
                        .rev()
                        .collect();
                }
                show("Модель анализирует текст…", &self.summary);
            }
            Some("response.reasoning_summary_text.done") => {
                let latest = v["text"].as_str().unwrap_or(&self.summary);
                show(
                    "Модель анализирует текст…",
                    &latest.chars().take(1000).collect::<String>(),
                );
                self.summary.clear();
            }
            Some("response.output_text.delta") => {
                if self.text.is_empty() {
                    show("Получаем ответ…", "")
                }
                self.text.push_str(v["delta"].as_str().unwrap_or_default());
            }
            Some("response.completed") => {
                if self.text.is_empty() {
                    for msg in v["response"]["output"]
                        .as_array()
                        .into_iter()
                        .flatten()
                        .filter(|m| m["type"] == "message")
                    {
                        for block in msg["content"]
                            .as_array()
                            .into_iter()
                            .flatten()
                            .filter(|b| b["type"] == "output_text")
                        {
                            self.text
                                .push_str(block["text"].as_str().unwrap_or_default());
                        }
                    }
                }
                self.done = true;
            }
            Some("response.failed" | "response.incomplete" | "error") => self.failed = true,
            _ => {}
        }
    }
}

fn body(open: bool, settings: &AssistantSettings, instruction: &str, text: &str) -> Value {
    let mut body = if open {
        json!({"model":settings.model,"store":false,"stream":true,"instructions":instruction,"input":text,"text":{"format":{"type":"json_object"}},"reasoning":{"summary":"auto"}})
    } else {
        json!({"model":settings.model,"system":instruction,"max_tokens":8192,"messages":[{"role":"user","content":text}]})
    };
    if !settings.effort.is_empty() {
        if open {
            body["reasoning"]["effort"] = json!(settings.effort)
        } else {
            body["thinking"] = json!({"type":"adaptive"});
            body["output_config"] = json!({"effort":settings.effort});
        }
    }
    body
}

pub(super) fn provider_call(
    provider: Provider,
    settings: &AssistantSettings,
    key: &str,
    instruction: &str,
    text: &str,
    mut show: impl FnMut(&str, &str),
) -> Result<String> {
    let mut events = Events::default();
    if provider == Provider::Codex {
        let mut cmd = cli("codex")?;
        cmd.args([
            "exec",
            "--ephemeral",
            "--ignore-user-config",
            "--skip-git-repo-check",
            "--sandbox",
            "read-only",
            "-c",
            "web_search=\"disabled\"",
            "-c",
            "approval_policy=\"never\"",
            "-c",
            "project_doc_max_bytes=0",
            "-c",
            "model_reasoning_summary=\"auto\"",
            "-c",
            "show_raw_agent_reasoning=false",
            "--disable",
            "apps",
            "--disable",
            "hooks",
            "--disable",
            "shell_tool",
            "--disable",
            "plugins",
            "--disable",
            "browser_use",
            "--disable",
            "computer_use",
            "--disable",
            "multi_agent",
            "--color",
            "never",
            "--json",
        ]);
        if !settings.model.is_empty() {
            cmd.args(["--model", &settings.model]);
        }
        if !settings.effort.is_empty() {
            cmd.args([
                "-c",
                &format!("model_reasoning_effort=\"{}\"", settings.effort),
            ]);
        }
        cmd.arg("-");
        let result = run(
            cmd,
            &format!("{instruction}\n\n{text}"),
            Duration::from_secs(300),
            |row| events.codex(row, &mut show),
        )?;
        if !result.success || events.failed {
            return Err(result.failure(provider));
        }
    } else {
        if key.is_empty()
            || key.len() > 1024
            || !key
                .bytes()
                .all(|c| c.is_ascii_graphic() && !matches!(c, b'\\' | b'"'))
        {
            return Err(error("Укажите ключ API в настройках."));
        }
        if provider == Provider::Claude {
            let mut cmd = cli("claude")?;
            cmd.args([
                "--bare",
                "--print",
                "--tools",
                "",
                "--strict-mcp-config",
                "--disable-slash-commands",
                "--no-session-persistence",
                "--output-format",
                "text",
                "--model",
                &settings.model,
            ]);
            if !settings.effort.is_empty() {
                cmd.args(["--effort", &settings.effort]);
            }
            cmd.env("ANTHROPIC_API_KEY", key);
            let result = run(
                cmd,
                &format!("{instruction}\n\n{text}"),
                Duration::from_secs(300),
                |_| {},
            )?;
            if !result.success {
                return Err(result.failure(provider));
            }
            return String::from_utf8(result.stdout).map_err(|_| invalid());
        }
        let open = provider == Provider::OpenAi;
        let (endpoint, headers) = if open {
            (
                "https://api.openai.com/v1/responses",
                format!("header = \"Authorization: Bearer {key}\""),
            )
        } else {
            (
                "https://api.anthropic.com/v1/messages",
                format!(
                    "header = \"x-api-key: {key}\"\nheader = \"anthropic-version: 2023-06-01\""
                ),
            )
        };
        // No raw data in argv or on disk. No .curlrc, redirects or retries.
        let payload = body(open, settings, instruction, text);
        let config = format!(
            "url = \"{endpoint}\"\nheader = \"Content-Type: application/json\"\n{headers}\ndata-binary = {}\n",
            serde_json::to_string(&payload.to_string())?
        );
        #[cfg(windows)]
        let curl = std::path::Path::new(&std::env::var_os("SystemRoot").ok_or_else(failed)?)
            .join("System32/curl.exe");
        #[cfg(not(windows))]
        let curl = crate::desktop::curl_path();
        let mut cmd = Command::new(curl);
        cmd.args([
            "-q",
            "--silent",
            "--include",
            "--suppress-connect-headers",
            "--no-buffer",
            "--proto",
            "=https",
            "--max-time",
            "240",
            "--max-filesize",
            "16777216",
            "--config",
            "-",
        ]);
        let mut header = true;
        let result = run(cmd, &config, Duration::from_secs(245), |row| {
            events.api(open, row, &mut show, &mut header)
        })?;
        if !result.success {
            return Err(match result.code {
                5 | 6 | 7 | 52 | 55 | 56 => error(OFFLINE),
                28 => error(TIMEOUT),
                _ => failed(),
            });
        }
        if events.status != 200 || events.failed {
            return Err(classify(
                provider,
                events.status,
                &String::from_utf8_lossy(&result.stdout),
                events.retry,
            ));
        }
        if !open {
            let data: Value = serde_json::from_slice(&events.body).map_err(|_| invalid())?;
            for block in data["content"]
                .as_array()
                .into_iter()
                .flatten()
                .filter(|b| b["type"] == "text")
            {
                events
                    .text
                    .push_str(block["text"].as_str().unwrap_or_default());
            }
            events.done = true;
        }
    }
    if !events.done || events.text.is_empty() || events.text.len() > 4 * 1024 * 1024 {
        return Err(invalid());
    }
    Ok(events.text)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn send_only_public_events_and_never_raw_thinking() {
        let mut events = Events::default();
        let mut displayed = Vec::new();
        let mut header = true;
        for line in [
            "HTTP/2 200",
            "",
            r#"data: {"type":"response.reasoning_text.delta","delta":"raw"}"#,
            r#"data: {"type":"response.reasoning_summary_text.delta","delta":"public"}"#,
            r#"data: {"type":"response.output_text.delta","delta":"final"}"#,
            r#"data: {"type":"response.completed"}"#,
        ] {
            events.api(
                true,
                line.as_bytes(),
                &mut |_, s| displayed.push(s.to_owned()),
                &mut header,
            );
        }
        assert_eq!(displayed, ["public", ""]);
        assert_eq!(events.text, "final");
        assert!(events.done);
        for line in [
            r#"{"type":"item.completed","item":{"type":"raw_reasoning","text":"never"}}"#,
            r#"{"type":"item.completed","item":{"type":"reasoning","text":"summary"}}"#,
        ] {
            events.codex(line.as_bytes(), &mut |_, s| displayed.push(s.to_owned()));
        }
        assert_eq!(displayed.last().unwrap(), "summary");
        assert_eq!(displayed.len(), 3);
    }

    #[test]
    fn errors_never_contain_provider_details() {
        for (code, message) in [(401, REJECTED), (429, RATE), (403, DENIED), (504, TIMEOUT)] {
            assert_eq!(
                classify(Provider::Anthropic, code, "private", 0).to_string(),
                message
            );
        }
        assert_eq!(
            classify(Provider::OpenAi, 429, "insufficient_quota", 0).to_string(),
            QUOTA
        );
        assert_eq!(
            classify(Provider::Codex, 0, "dns error: private", 0).to_string(),
            OFFLINE
        );
        assert!(
            classify(Provider::OpenAi, 429, "", 90)
                .to_string()
                .contains("90")
        );
        assert_eq!(
            classify(Provider::Codex, 401, "private", 0).to_string(),
            login_error().to_string()
        );
    }

    #[test]
    fn effort_is_sent_to_the_selected_api() {
        let s = AssistantSettings {
            model: "test".into(),
            effort: "high".into(),
            ..Default::default()
        };
        assert_eq!(body(true, &s, "x", "y")["reasoning"]["effort"], "high");
        let anthropic = body(false, &s, "x", "y");
        assert_eq!(anthropic["thinking"]["type"], "adaptive");
        assert_eq!(anthropic["output_config"]["effort"], "high");
    }
}
