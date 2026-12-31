use std::ffi::{CStr, CString, c_char};
use std::panic::{AssertUnwindSafe, catch_unwind};
use std::path::PathBuf;
use zvuk_core::{
    ExportFormat, ExportOptions, Library, Recording, SpeechModel, Storage, Transcript,
};

/// Release a UTF-8 result allocated by this library.
/// # Safety
/// `value` must be null or an owned result pointer from this library. Pass it
/// exactly once, without modifying the terminating NUL or the string length.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zvuk_string_free(value: *mut c_char) {
    if !value.is_null() {
        drop(unsafe { CString::from_raw(value) });
    }
}

fn json<T: serde::Serialize>(value: T) -> *mut c_char {
    let value = serde_json::to_string(&value)
        .unwrap_or_else(|_| "{\"ok\":false,\"error\":\"serialization\"}".into());
    CString::new(value)
        .unwrap_or_else(|_| CString::new("{\"ok\":false,\"error\":\"nul\"}").unwrap())
        .into_raw()
}
fn result<T: serde::Serialize>(value: zvuk_core::Result<T>) -> *mut c_char {
    match value {
        Ok(value) => json(serde_json::json!({"ok":true,"value":value})),
        Err(error) => json(serde_json::json!({"ok":false,"error":error.to_string()})),
    }
}
unsafe fn text<'a>(value: *const c_char) -> Result<&'a str, String> {
    if value.is_null() {
        return Err("null string".into());
    }
    unsafe { CStr::from_ptr(value) }
        .to_str()
        .map_err(|_| "invalid UTF-8".into())
}
fn protect<T>(f: impl FnOnce() -> T, fallback: impl FnOnce() -> T) -> T {
    catch_unwind(AssertUnwindSafe(f)).unwrap_or_else(|_| fallback())
}
fn protect_json(f: impl FnOnce() -> *mut c_char) -> *mut c_char {
    protect(f, || {
        json(serde_json::json!({"ok":false,"error":"internal panic"}))
    })
}

pub struct ZvukStore {
    store: Storage,
    library: Library,
}
/// # Safety
/// `root` must be null or point to a readable NUL-terminated UTF-8 string.
/// Close a non-null result exactly once with `zvuk_store_close`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zvuk_store_open(root: *const c_char) -> *mut ZvukStore {
    protect::<*mut ZvukStore>(
        || {
            let root = match unsafe { text(root) } {
                Ok(value) if !value.is_empty() => value,
                _ => return std::ptr::null_mut(),
            };
            let store = Storage::new(PathBuf::from(root));
            match store.load() {
                Ok(library) => Box::into_raw(Box::new(ZvukStore { store, library })),
                Err(_) => std::ptr::null_mut(),
            }
        },
        std::ptr::null_mut,
    )
}
/// # Safety
/// `store` must be null or an open, exclusively owned handle. No concurrent
/// or subsequent access to this handle is permitted.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zvuk_store_close(store: *mut ZvukStore) {
    if !store.is_null() {
        drop(unsafe { Box::from_raw(store) });
    }
}
unsafe fn context<'a>(pointer: *mut ZvukStore) -> Result<&'a mut ZvukStore, String> {
    unsafe { pointer.as_mut() }.ok_or_else(|| "null store".into())
}

/// # Safety
/// Pass null or an open handle with exclusive access during the call.
/// Free the result with `zvuk_string_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zvuk_store_library(store: *mut ZvukStore) -> *mut c_char {
    protect_json(|| match unsafe { context(store) } {
        Ok(context) => json(&context.library),
        Err(error) => json(serde_json::json!({"ok":false,"error":error})),
    })
}
/// # Safety
/// Pass null or a live, exclusive store handle. `json_value` must be null or
/// readable NUL-terminated UTF-8. Free the result with `zvuk_string_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zvuk_store_save(
    store: *mut ZvukStore,
    json_value: *const c_char,
) -> *mut c_char {
    protect_json(|| {
        let parsed = (|| -> zvuk_core::Result<(Storage, Library)> {
            let context = unsafe { context(store) }
                .map_err(|_| zvuk_core::CoreError::InvalidArgument("store"))?;
            let raw = unsafe { text(json_value) }
                .map_err(|_| zvuk_core::CoreError::InvalidArgument("JSON"))?;
            if raw.len() > 256 * 1024 * 1024 {
                return Err(zvuk_core::CoreError::InvalidArgument("library too large"));
            }
            let library: Library = serde_json::from_str(raw)?;
            Ok((context.store.clone(), library))
        })();
        match parsed {
            Ok((storage, library)) => match storage.save(&library) {
                Ok(()) => {
                    if let Ok(context) = unsafe { context(store) } {
                        context.library = library;
                    }
                    result(Ok(true))
                }
                Err(error) => result::<bool>(Err(error)),
            },
            Err(error) => result::<bool>(Err(error)),
        }
    })
}

/// Returns a Transcript object in `value`, with no nested JSON encoding.
/// # Safety
/// Inputs must be null or readable NUL-terminated UTF-8 for the call.
/// Free the result with `zvuk_string_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zvuk_transcript_edit(
    snapshot: *const c_char,
    command: *const c_char,
) -> *mut c_char {
    protect_json(|| {
        let parsed = (|| -> zvuk_core::Result<Transcript> {
            let snapshot: Recording = serde_json::from_str(
                unsafe { text(snapshot) }
                    .map_err(|_| zvuk_core::CoreError::InvalidArgument("snapshot"))?,
            )?;
            let command: Edit = serde_json::from_str(
                unsafe { text(command) }
                    .map_err(|_| zvuk_core::CoreError::InvalidArgument("command"))?,
            )?;
            let mut result = snapshot.transcript;
            match command {
                Edit::Split { seconds } => result.split(seconds)?,
                Edit::Retime {
                    index,
                    start,
                    end,
                    duration,
                } => result.retime(index, start, end, duration)?,
                Edit::Merge { start, end } => {
                    if !result.merge(start..end) {
                        return Err(zvuk_core::CoreError::InvalidEdit("merge range"));
                    }
                }
                Edit::Move {
                    index,
                    start,
                    seconds,
                    duration,
                } => result.move_boundary(index, start, seconds, duration)?,
                Edit::MergeSpeaker {
                    source,
                    target,
                    manual,
                } => {
                    result
                        .merge_speaker(source, target, manual)
                        .ok_or(zvuk_core::CoreError::InvalidEdit("speaker"))?;
                }
                Edit::SetText { index, text } => {
                    let phrase = result
                        .phrases
                        .get_mut(index)
                        .ok_or(zvuk_core::CoreError::InvalidEdit("phrase"))?;
                    phrase.set_text(text);
                }
            }
            Ok(result)
        })();
        result(parsed)
    })
}
#[derive(serde::Deserialize)]
#[serde(tag = "op", rename_all = "snake_case")]
enum Edit {
    Retime {
        index: usize,
        start: f64,
        end: f64,
        duration: f64,
    },
    Split {
        seconds: f64,
    },
    Merge {
        start: usize,
        end: usize,
    },
    Move {
        index: usize,
        start: bool,
        seconds: f64,
        duration: f64,
    },
    MergeSpeaker {
        source: i32,
        target: i32,
        manual: bool,
    },
    SetText {
        index: usize,
        text: String,
    },
}

/// # Safety
/// Inputs must be null or readable NUL-terminated UTF-8 for the call.
/// Free the result with `zvuk_string_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zvuk_export(
    snapshot: *const c_char,
    options: *const c_char,
) -> *mut c_char {
    protect_json(|| {
        let parsed = (|| -> zvuk_core::Result<String> {
            let record: Recording = serde_json::from_str(
                unsafe { text(snapshot) }
                    .map_err(|_| zvuk_core::CoreError::InvalidArgument("snapshot"))?,
            )?;
            let options: Export = serde_json::from_str(
                unsafe { text(options) }
                    .map_err(|_| zvuk_core::CoreError::InvalidArgument("options"))?,
            )?;
            options.options().render(&record)
        })();
        result(parsed)
    })
}
#[derive(serde::Deserialize)]
struct Export {
    format: String,
    #[serde(default = "yes")]
    speakers: bool,
    #[serde(default = "yes")]
    timecodes: bool,
    #[serde(default)]
    clean: bool,
    #[serde(default)]
    english: bool,
}
fn yes() -> bool {
    true
}
impl Export {
    fn options(&self) -> ExportOptions {
        ExportOptions {
            format: match self.format.as_str() {
                "srt" => ExportFormat::Srt,
                "vtt" => ExportFormat::Vtt,
                "json" => ExportFormat::Json,
                _ => ExportFormat::Txt,
            },
            speakers: self.speakers,
            timecodes: self.timecodes,
            clean: self.clean,
            english: self.english,
        }
    }
}

fn speech_model(value: &str) -> zvuk_core::Result<SpeechModel> {
    let model: SpeechModel = serde_json::from_value(serde_json::Value::String(value.to_owned()))
        .map_err(|_| zvuk_core::CoreError::InvalidArgument("model"))?;
    if !model.is_speech() {
        return Err(zvuk_core::CoreError::InvalidArgument("not a speech model"));
    }
    Ok(model)
}

fn local_file(value: &str, name: &'static str) -> zvuk_core::Result<PathBuf> {
    if value.is_empty() {
        return Err(zvuk_core::CoreError::InvalidArgument(name));
    }
    let path =
        zvuk_core::source::local_path(value).ok_or(zvuk_core::CoreError::InvalidArgument(name))?;
    if !path.is_file() {
        return Err(zvuk_core::CoreError::InvalidArgument(name));
    }
    Ok(path)
}

/// Recognize a local audio/video file with a local GGUF speech model. `model`
/// is a stable `SpeechModel` ID: `gigaam-v4-e2e-rnnt`, `gigaam-v3-e2e-rnnt`,
/// `whisper-small` or `whisper-large-v3-turbo`. `language` may be empty.
///
/// Returns owned UTF-8 `{"ok":true,"value":<Transcript>}` JSON, or an
/// `{"ok":false,"error":...}` result for invalid input, recognition failure,
/// a caught panic, or a build without the `asr` feature. The caller must free
/// the returned pointer with `zvuk_string_free`. This blocking call belongs on
/// a worker thread; input strings are borrowed only for the duration of the
/// call and must be valid NUL-terminated UTF-8.
/// # Safety
/// Each non-null input must stay readable through its terminating NUL.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zvuk_recognize_file(
    source: *const c_char,
    model_path: *const c_char,
    language: *const c_char,
    model: *const c_char,
) -> *mut c_char {
    protect_json(|| {
        let parsed = (|| -> zvuk_core::Result<Transcript> {
            let source = unsafe { text(source) }
                .map_err(|_| zvuk_core::CoreError::InvalidArgument("source"))?;
            let model_path = unsafe { text(model_path) }
                .map_err(|_| zvuk_core::CoreError::InvalidArgument("model path"))?;
            let language = unsafe { text(language) }
                .map_err(|_| zvuk_core::CoreError::InvalidArgument("language"))?;
            let model = unsafe { text(model) }
                .map_err(|_| zvuk_core::CoreError::InvalidArgument("model"))?;
            let model = speech_model(model)?;
            let source = local_file(source, "source")?;
            let model_path = local_file(model_path, "model path")?;

            #[cfg(feature = "asr")]
            {
                zvuk_core::asr::recognize_file(&source, &model_path, language, model)
            }
            #[cfg(not(feature = "asr"))]
            {
                let _ = (source, model_path, language, model);
                Err(zvuk_core::CoreError::Unsupported)
            }
        })();
        result(parsed)
    })
}

#[cfg(feature = "asr")]
type Processed = zvuk_core::asr::ProcessedFile;
#[cfg(not(feature = "asr"))]
type Processed = ();

/// Full local import pipeline: recognition, managed media copy, waveform and
/// source/copy integrity checks. `root` is the application storage directory,
/// `id` is a canonical UUID for the new recording. JSON contains ProcessedFile.
/// # Safety
/// Inputs must be null or readable NUL-terminated UTF-8 for the call.
/// Free the result with `zvuk_string_free`.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zvuk_process_file(
    source: *const c_char,
    model_path: *const c_char,
    language: *const c_char,
    model: *const c_char,
    root: *const c_char,
    id: *const c_char,
) -> *mut c_char {
    protect_json(|| {
        let parsed = (|| -> zvuk_core::Result<Processed> {
            let source = unsafe { text(source) }
                .map_err(|_| zvuk_core::CoreError::InvalidArgument("source"))?;
            let model_path = unsafe { text(model_path) }
                .map_err(|_| zvuk_core::CoreError::InvalidArgument("model path"))?;
            let language = unsafe { text(language) }
                .map_err(|_| zvuk_core::CoreError::InvalidArgument("language"))?;
            let model = unsafe { text(model) }
                .map_err(|_| zvuk_core::CoreError::InvalidArgument("model"))?;
            let root = unsafe { text(root) }
                .map_err(|_| zvuk_core::CoreError::InvalidArgument("storage root"))?;
            let id = unsafe { text(id) }
                .map_err(|_| zvuk_core::CoreError::InvalidArgument("recording id"))?;
            let model = speech_model(model)?;
            let source = local_file(source, "source")?;
            let model_path = local_file(model_path, "model path")?;
            if root.is_empty() {
                return Err(zvuk_core::CoreError::InvalidArgument("storage root"));
            }
            let id = uuid::Uuid::parse_str(id)
                .map_err(|_| zvuk_core::CoreError::InvalidArgument("recording id"))?;
            let storage = Storage::new(root);

            #[cfg(feature = "asr")]
            {
                zvuk_core::asr::process_file(&source, &model_path, language, model, &storage, id)
            }
            #[cfg(not(feature = "asr"))]
            {
                let _ = (source, model_path, language, model, storage, id);
                Err(zvuk_core::CoreError::Unsupported)
            }
        })();
        result(parsed)
    })
}

/// Return the pinned catalog with verified installation status. Run on a worker.
/// # Safety
/// Pass a NUL-terminated UTF-8 library root. Free the result with zvuk_string_free.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zvuk_models(root: *const c_char) -> *mut c_char {
    protect_json(|| {
        let Ok(root) = (unsafe { text(root) }) else {
            return result::<()>(Err(zvuk_core::CoreError::InvalidArgument("root")));
        };
        if root.is_empty() {
            return result::<()>(Err(zvuk_core::CoreError::InvalidArgument("root")));
        }
        #[cfg(feature = "asr")]
        {
            result(Ok(zvuk_core::models::catalog(&Storage::new(root))))
        }
        #[cfg(not(feature = "asr"))]
        {
            result::<()>(Err(zvuk_core::CoreError::Unsupported))
        }
    })
}

/// Blocking, explicit model download. Return 0 from progress to cancel.
/// # Safety
/// The UTF-8 input strings and callback must remain valid throughout the call.
/// The callback may not unwind. Free the result with zvuk_string_free.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zvuk_install_model(
    root: *const c_char,
    model: *const c_char,
    progress: Option<extern "C" fn(u64, u64) -> i32>,
) -> *mut c_char {
    protect_json(|| {
        let op = (|| -> zvuk_core::Result<bool> {
            let invalid = || zvuk_core::CoreError::InvalidArgument("model or root");
            let root = unsafe { text(root) }.map_err(|_| invalid())?;
            let id = unsafe { text(model) }.map_err(|_| invalid())?;
            if root.is_empty() {
                return Err(invalid());
            }
            let model: SpeechModel = serde_json::from_value(id.into()).map_err(|_| invalid())?;
            #[cfg(feature = "asr")]
            {
                zvuk_core::models::install(&Storage::new(root), model, |n, total| {
                    progress.is_none_or(|f| f(n, total) != 0)
                })?;
                Ok(true)
            }
            #[cfg(not(feature = "asr"))]
            {
                let _ = (progress, model);
                Err(zvuk_core::CoreError::Unsupported)
            }
        })();
        result(op)
    })
}

/// Analyze the managed copy on a worker. Returns assignments without changing the index.
/// # Safety
/// Pass NUL-terminated UTF-8 strings. Free the result with zvuk_string_free.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn zvuk_speakers(
    root: *const c_char,
    snapshot: *const c_char,
) -> *mut c_char {
    protect_json(|| {
        #[cfg(feature = "asr")]
        {
            result((|| {
                let root = unsafe { text(root) }
                    .map_err(|_| zvuk_core::CoreError::InvalidArgument("root"))?;
                if root.is_empty() {
                    return Err(zvuk_core::CoreError::InvalidArgument("root"));
                }
                let json = unsafe { text(snapshot) }
                    .map_err(|_| zvuk_core::CoreError::InvalidArgument("snapshot"))?;
                zvuk_core::speakers::analyze(&Storage::new(root), &serde_json::from_str(json)?)
            })())
        }
        #[cfg(not(feature = "asr"))]
        {
            let _ = (root, snapshot);
            result::<()>(Err(zvuk_core::CoreError::Unsupported))
        }
    })
}

#[unsafe(no_mangle)]
pub extern "C" fn zvuk_core_abi_version() -> u32 {
    1
}

#[cfg(test)]
mod tests {
    use super::*;

    fn take_json(pointer: *mut c_char) -> serde_json::Value {
        assert!(!pointer.is_null());
        let json = unsafe { CStr::from_ptr(pointer) }
            .to_str()
            .expect("UTF-8 result")
            .to_owned();
        unsafe { zvuk_string_free(pointer) };
        serde_json::from_str(&json).expect("JSON result")
    }

    #[test]
    fn edits_return_typed_transcripts_to_windows() {
        let mut record = Recording::new("test.mp3".into());
        record
            .transcript
            .phrases
            .push(zvuk_core::Phrase::new(0.0, 2.0, 0, "one two"));
        record
            .transcript
            .phrases
            .push(zvuk_core::Phrase::new(2.0, 4.0, 0, "three"));
        let snapshot = CString::new(serde_json::to_string(&record).unwrap()).unwrap();
        for (command, first) in [
            (r#"{"op":"set_text","index":0,"text":"текст"}"#, "текст"),
            (r#"{"op":"merge","start":0,"end":2}"#, "one two three"),
            (r#"{"op":"split","seconds":1.0}"#, "one"),
            (
                r#"{"op":"move","index":0,"start":true,"seconds":0.5,"duration":4}"#,
                "one two",
            ),
        ] {
            let cmd = CString::new(command).unwrap();
            let result =
                take_json(unsafe { zvuk_transcript_edit(snapshot.as_ptr(), cmd.as_ptr()) });
            assert_eq!(result["ok"], true);
            let transcript: Transcript = serde_json::from_value(result["value"].clone()).unwrap();
            assert_eq!(transcript.phrases[0].text, first);
        }
    }

    #[test]
    fn panic_is_contained_at_json_boundary() {
        let v = take_json(protect_json(|| panic!("synthetic failure")));
        assert_eq!(v["error"], "internal panic");
    }

    #[test]
    fn model_download_rejects_unknown_ids_before_connecting() {
        let bad = c"https://invalid.test/other-file.gguf";
        let v = take_json(unsafe { zvuk_install_model(c".".as_ptr(), bad.as_ptr(), None) });
        assert_eq!(v["ok"], false);
        assert_eq!(
            take_json(unsafe { zvuk_models(std::ptr::null()) })["ok"],
            false
        );
    }

    #[test]
    fn exports_follow_the_edited_snapshot_in_all_formats() {
        let mut record: Library =
            serde_json::from_str(include_str!("../../fixtures/library-v1.json")).unwrap();
        let item = &mut record.recordings[0];
        let original = CString::new(serde_json::to_string(item).unwrap()).unwrap();
        let op = CString::new(r#"{"op":"set_text","index":0,"text":"Сроки < 5 дней & бюджет"}"#)
            .unwrap();
        let reply = take_json(unsafe { zvuk_transcript_edit(original.as_ptr(), op.as_ptr()) });
        item.transcript = serde_json::from_value(reply["value"].clone()).unwrap();
        item.transcript.names[0] = "Ирина".into();
        assert!(item.transcript.phrases[0].word_starts.is_none());
        let saved = CString::new(serde_json::to_string(item).unwrap()).unwrap();
        let render = |format: &str| {
            let args = CString::new(serde_json::json!({"format":format}).to_string()).unwrap();
            let result = take_json(unsafe { zvuk_export(saved.as_ptr(), args.as_ptr()) });
            result["value"].as_str().unwrap().to_owned()
        };
        assert!(render("txt").starts_with("[00:00] Ирина: Сроки < 5 дней & бюджет"));
        let srt = render("srt");
        assert!(srt.starts_with(
            "1\n00:00:00,120 --> 00:00:02,540\nИрина: Сроки &lt; 5 дней &amp; бюджет"
        ));
        assert!(render("vtt").starts_with("WEBVTT\n\n00:00:00.120 --> 00:00:02.540"));
        let data: serde_json::Value = serde_json::from_str(&render("json")).unwrap();
        assert_eq!(data["segments"][0]["speaker_name"], "Ирина");
        assert_eq!(data["segments"][1]["text"], item.transcript.phrases[1].text);
    }

    #[test]
    fn recognition_uses_library_speech_model_ids() {
        for id in [
            "gigaam-v4-e2e-rnnt",
            "gigaam-v3-e2e-rnnt",
            "whisper-small",
            "whisper-large-v3-turbo",
        ] {
            assert_eq!(speech_model(id).expect("speech model").id(), id);
        }
        for id in [
            "pyannote-community-1",
            "silero-vad-v6.3",
            "silero-vad-v6.2",
            "unknown",
            "",
        ] {
            assert!(speech_model(id).is_err());
        }
    }

    #[test]
    fn recognition_returns_json_for_null_input() {
        let value = take_json(unsafe {
            zvuk_recognize_file(
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
            )
        });
        assert_eq!(value["ok"], false);
        assert_eq!(value["error"], "invalid argument: source");
    }
    #[test]
    fn process_returns_json_for_null_input() {
        let value = take_json(unsafe {
            zvuk_process_file(
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
                std::ptr::null(),
            )
        });
        assert_eq!(value["ok"], false);
        assert_eq!(value["error"], "invalid argument: source");
    }
}
