use std::path::PathBuf;
use zvuk_core::{SpeechModel, asr};

fn main() {
    let source = std::env::args_os()
        .nth(1)
        .map(PathBuf::from)
        .expect("audio path");
    let model = std::env::args_os()
        .nth(2)
        .map(PathBuf::from)
        .expect("GGUF model path");
    let started = std::time::Instant::now();
    match asr::recognize_file(&source, &model, "", SpeechModel::GigaAm4) {
        Ok(transcript) => {
            println!(
                "recognized {} phrases in {:.2?}",
                transcript.phrases.len(),
                started.elapsed()
            );
            println!("{}", serde_json::to_string(&transcript).expect("JSON"));
        }
        Err(error) => {
            eprintln!("recognition failed: {error}");
            std::process::exit(2);
        }
    }
}
