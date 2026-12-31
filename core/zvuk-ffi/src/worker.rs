//! Desktop worker: one request per process; sensitive input only on stdin.
use serde_json::{Value, json};
use std::io::{Read, Write};
use zvuk_core::{Storage, studio};

fn run() -> Result<Value, String> {
    let mut bytes = Vec::new();
    std::io::stdin()
        .take(128 * 1024 * 1024)
        .read_to_end(&mut bytes)
        .map_err(|_| "Ошибка ввода")?;
    let request: Value = serde_json::from_slice(&bytes).map_err(|_| "Повреждён запрос")?;
    let root = std::env::var_os("ZVUKOPIS_LIBRARY").ok_or("Не задана медиатека")?;
    studio::run(&Storage::new(root), request).map_err(|e| e.to_string())
}

fn main() {
    std::panic::set_hook(Box::new(|_| {}));
    let reply = match std::panic::catch_unwind(run) {
        Ok(Ok(value)) => json!({"ok":true,"value":value}),
        Ok(Err(error)) => json!({"ok":false,"error":error}),
        Err(_) => json!({"ok":false,"error":"Ошибка рабочего процесса."}),
    };
    let _ = std::io::stdout()
        .lock()
        .write_all(reply.to_string().as_bytes());
}
