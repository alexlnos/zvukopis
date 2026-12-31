//! Commands shared by the desktop workers. No raw payloads go to stderr.
use crate::{CoreError, Recording, Result, Storage, assistant, capture, speakers, storage};
use icu_normalizer::ComposingNormalizerBorrowed;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use unicode_segmentation::UnicodeSegmentation;
use uuid::Uuid;

#[derive(Serialize, Deserialize)]
struct Voice {
    id: Uuid,
    name: String,
    features: Vec<f32>,
}

fn id(input: &Value) -> Result<Uuid> {
    serde_json::from_value(input["id"].clone()).map_err(Into::into)
}

// Preserve the original spelling. Fold width variants before NFC so that,
// for instance, half-width kana with a voiced mark compare as a single letter.
fn voice_key(name: &str) -> String {
    let width = ComposingNormalizerBorrowed::new_nfkc();
    let letters = name.trim().chars().map(|c| match c {
        '\u{3000}' | '\u{ff01}'..='\u{ffef}' => {
            width.normalize_iter(std::iter::once(c)).next().unwrap_or(c)
        }
        _ => c,
    });
    ComposingNormalizerBorrowed::new_nfc()
        .normalize_iter(letters.flat_map(char::to_lowercase))
        .collect()
}

/// Validate a display name before saving and return its duplicate-detection key.
/// Count extended grapheme clusters as Swift String.count does.
pub fn voice_name_key(name: &str) -> Result<String> {
    static CONTROL: std::sync::LazyLock<regex::Regex> =
        std::sync::LazyLock::new(|| regex::Regex::new(r"[\p{Cc}\p{Cf}\p{Zl}\p{Zp}]").unwrap());
    let name = name.trim();
    if name.is_empty() || name.graphemes(true).nth(100).is_some() || CONTROL.is_match(name) {
        return Err(CoreError::InvalidVoiceName);
    }
    let key = voice_key(name);
    if key == voice_key(crate::UNASSIGNED) || key == "unassigned" {
        return Err(CoreError::InvalidVoiceName);
    }
    Ok(key)
}

fn check_voice_name(voices: &[Voice], name: &str, except: Option<Uuid>) -> Result<()> {
    let key = voice_name_key(name)?;
    if voices
        .iter()
        .any(|v| Some(v.id) != except && voice_key(&v.name) == key)
    {
        return Err(CoreError::DuplicateVoiceName);
    }
    Ok(())
}

fn profile(store: &Storage, input: &Value, action: &str) -> Result<Value> {
    let path = store.root().join("VoiceProfiles.json");
    storage::private_dir(store.root())?;
    let _lock = storage::exclusive_lock(&store.root().join(".profiles.lock"))?;
    let mut voices: Vec<Voice> = if path.try_exists()? {
        serde_json::from_slice(&std::fs::read(&path)?)?
    } else {
        Vec::new()
    };
    if action == "profiles" {
        return Ok(Value::Array(
            voices
                .iter()
                .map(|v| json!({"id":v.id,"name":v.name}))
                .collect(),
        ));
    }
    let name = input["name"].as_str().unwrap_or("").trim();
    match action {
        "forget" | "rename" => {
            let id = id(input)?;
            let i = voices
                .iter()
                .position(|v| v.id == id)
                .ok_or(CoreError::StaleLibrary)?;
            if action == "forget" {
                voices.remove(i);
            } else {
                check_voice_name(&voices, name, Some(id))?;
                voices[i].name = name.to_string();
            }
        }
        "enroll" | "compare" => {
            if input["confirmed"] != true {
                return Err(CoreError::InvalidArgument(
                    "Подтвердите использование образца голоса.",
                ));
            }
            if action == "enroll" {
                check_voice_name(&voices, name, None)?;
            } else {
                // Older builds allowed ambiguous and reserved names. They
                // remain available to rename/delete, never to apply as labels.
                let mut keys = std::collections::HashSet::new();
                for voice in &voices {
                    if !keys.insert(voice_name_key(&voice.name)?) {
                        return Err(CoreError::DuplicateVoiceName);
                    }
                }
            }
            let mut record = record(store, input)?;
            let speaker = serde_json::from_value(input["speaker"].clone())?;
            if record.transcript.is_unassigned(speaker) {
                return Err(CoreError::NoSpeakers);
            }
            if !input["phraseIds"].is_null() {
                let ids: Vec<Uuid> = serde_json::from_value(input["phraseIds"].clone())?;
                let selected: std::collections::HashSet<_> = ids.iter().collect();
                record
                    .transcript
                    .phrases
                    .retain(|p| p.speaker == speaker && selected.contains(&p.id));
                if ids.is_empty() || record.transcript.phrases.len() != ids.len() {
                    return Err(CoreError::StaleLibrary);
                }
            }
            let features = speakers::sample(store, &record, speaker)?;
            if action == "compare" {
                let mut scores: Vec<_> = voices
                    .iter()
                    .map(|v| (speakers::compare_sample(&features, &v.features), &v.name))
                    .collect();
                scores.sort_by(|a, b| b.0.total_cmp(&a.0));
                return Ok(Value::Array(
                    scores
                        .into_iter()
                        .take(5)
                        .map(|(score, name)| json!({"name":name,"similarity":score}))
                        .collect(),
                ));
            }
            voices.push(Voice {
                id: Uuid::new_v4(),
                name: name.to_string(),
                features,
            });
        }
        _ => return Err(CoreError::Unsupported),
    }
    storage::private_json(&path, &voices)?;
    Ok(json!(true))
}

fn record(store: &Storage, input: &Value) -> Result<Recording> {
    let key = id(input)?;
    store
        .load()?
        .recordings
        .into_iter()
        .find(|r| r.id == key)
        .ok_or(CoreError::StaleLibrary)
}

pub fn run(store: &Storage, mut input: Value) -> Result<Value> {
    let action = input["action"].take();
    let action = action
        .as_str()
        .ok_or(CoreError::InvalidArgument("action"))?;
    match action {
        "recognize" => {
            let r: Recording = serde_json::from_value(input["record"].take())?;
            let model = store
                .models()
                .join(r.model.filename().ok_or(CoreError::InvalidModel)?);
            Ok(serde_json::to_value(crate::asr::process_file(
                &r.source,
                &model,
                &r.language,
                r.model,
                store,
                r.id,
            )?)?)
        }
        "media_info" | "reduce_copy" | "finish_copy" | "verify_trash" => {
            crate::copies::run(store, id(&input)?, action, input)
        }
        "assistant_preferences"
        | "assistant_configure"
        | "codex_status"
        | "codex_models"
        | "codex_login" => assistant::settings(store, action, input),
        "preferences" | "configure" | "metric" | "update" | "install_update" | "local_model"
        | "find_models" | "desktop_status" | "update_control" | "remove_model" => {
            crate::desktop::run(store, action, input)
        }
        "voices" => {
            let mut r = record(store, &input)?;
            if input["keepManual"] == false {
                for phrase in &mut r.transcript.phrases {
                    phrase.manual_speaker = None;
                }
            }
            if !input["speakerCount"].is_null() {
                let count: i32 = serde_json::from_value(input["speakerCount"].take())?;
                if !(0..=32).contains(&count) {
                    return Err(CoreError::InvalidArgument("speaker count"));
                }
                r.speaker_count = (count > 0).then_some(count);
            }
            Ok(serde_json::to_value(speakers::analyze(store, &r)?)?)
        }
        "import_voices" => {
            let r = serde_json::from_value(input["record"].take())?;
            Ok(serde_json::to_value(speakers::annotate_import(store, &r)?)?)
        }
        "profiles" | "compare" | "enroll" | "forget" | "rename" => profile(store, &input, action),
        "preview" | "send" => {
            assistant::stored_request(store, &record(store, &input)?, input, action == "send")
        }
        "begin" => {
            let session: capture::Session = serde_json::from_value(input["session"].take())?;
            Ok(json!(capture::begin(store, &session)?))
        }
        "pending" => Ok(json!(capture::pending(store)?)),
        "finish" => Ok(serde_json::to_value(capture::finish(store, id(&input)?)?)?),
        "ack" => {
            capture::acknowledge(store, id(&input)?)?;
            Ok(json!(true))
        }
        _ => Err(CoreError::Unsupported),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn voice_profiles_count_graphemes_and_match_canonical_names() {
        for letter in ["е\u{301}", "и\u{306}\u{301}", "🇷🇺", "👍🏿"] {
            assert!(voice_name_key(&letter.repeat(100)).is_ok());
            assert!(matches!(
                voice_name_key(&letter.repeat(101)),
                Err(CoreError::InvalidVoiceName)
            ));
        }
        assert_eq!(
            voice_name_key("Йона").unwrap(),
            voice_name_key("и\u{306}она").unwrap()
        );
        assert_eq!(voice_name_key("ガ").unwrap(), voice_name_key("ｶﾞ").unwrap());
        let voices = [Voice {
            id: Uuid::new_v4(),
            name: "Élodie".into(),
            features: vec![1.],
        }];
        assert!(matches!(
            check_voice_name(&voices, "e\u{301}lodie", None),
            Err(CoreError::DuplicateVoiceName)
        ));
        assert!(check_voice_name(&voices, "Elodie", None).is_ok());
    }

    #[test]
    fn enroll_and_rename_share_voice_name_rules_without_rewriting_invalid_input() {
        let dir = tempfile::tempdir().unwrap();
        let store = Storage::new(dir.path());
        let file = dir.path().join("VoiceProfiles.json");
        let id = Uuid::new_v4();
        let voices = [
            Voice {
                id,
                name: "Анна".into(),
                features: vec![1.],
            },
            Voice {
                id: Uuid::new_v4(),
                name: "Иван Smith".into(),
                features: vec![2.],
            },
        ];
        storage::private_json(&file, &voices).unwrap();
        let before = std::fs::read(&file).unwrap();
        for action in ["enroll", "rename"] {
            let save = |name: &str| {
                run(
                    &store,
                    json!({"action":action,"confirmed":true,"name":name,"id":id}),
                )
            };
            for name in [
                "  ",
                "Без подписи",
                "Unassigned",
                "А\tБ",
                "А\u{202e}Б",
                "А\u{2028}Б",
                &"я".repeat(101),
                &"е\u{301}".repeat(101),
            ] {
                assert!(matches!(save(name), Err(CoreError::InvalidVoiceName)));
            }
            for name in [" Иван Smith ", "иван smith", "ИВАН　ＳＭＩＴＨ"] {
                assert!(matches!(save(name), Err(CoreError::DuplicateVoiceName)));
            }
            assert_eq!(std::fs::read(&file).unwrap(), before);
        }
        for name in [
            "АННА",
            &"Ж".repeat(100),
            &"🙂".repeat(100),
            &"е\u{301}".repeat(100),
            &"и\u{306}\u{301}".repeat(100),
        ] {
            run(
                &store,
                json!({"action":"rename","id":id,"name":format!(" {name} ")}),
            )
            .unwrap();
            let list = run(&store, json!({"action":"profiles"})).unwrap();
            assert_eq!(list[0]["name"], name);
        }
        let mut legacy = voices;
        legacy[0].name = "Без подписи".into();
        storage::private_json(&file, &legacy).unwrap();
        assert!(matches!(
            run(&store, json!({"action":"compare","confirmed":true})),
            Err(CoreError::InvalidVoiceName)
        ));
        run(&store, json!({"action":"rename","id":id,"name":"Анна"})).unwrap();
        let repaired: Vec<Voice> = serde_json::from_slice(&std::fs::read(file).unwrap()).unwrap();
        assert_eq!(repaired[0].features, vec![1.]);
    }

    #[test]
    fn profiles_do_not_expose_features_or_allow_silent_enrolment() {
        let dir = tempfile::tempdir().unwrap();
        let store = Storage::new(dir.path());
        assert!(run(&store, json!({"action":"enroll","name":"A"})).is_err());
        let id = Uuid::new_v4();
        storage::private_json(
            &dir.path().join("VoiceProfiles.json"),
            &[Voice {
                id,
                name: "A".into(),
                features: vec![1.],
            }],
        )
        .unwrap();
        run(&store, json!({"action":"rename","id":id,"name":"B"})).unwrap();
        assert_eq!(
            run(&store, json!({"action":"profiles"})).unwrap(),
            json!([{"id":id,"name":"B"}])
        );
        run(&store, json!({"action":"forget","id":id})).unwrap();
        assert_eq!(
            run(&store, json!({"action":"profiles"})).unwrap(),
            json!([])
        );
    }
}
