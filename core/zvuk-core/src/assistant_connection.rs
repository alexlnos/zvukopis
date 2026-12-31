//! Assistant preferences are independent from Library.json. Neither the
//! provider's raw output nor keys or public summaries belong in this file.
use super::*;
use crate::{Storage, storage};
use serde::{Deserialize, Serialize};
use std::collections::BTreeMap;
use std::time::Duration;

const COMMON: &[&str] = &["low", "medium", "high"];
const ADVANCED: &[&str] = &["low", "medium", "high", "xhigh", "max"];
const KNOWN: &[&str] = &[
    "none",
    "minimal",
    "low",
    "medium",
    "high",
    "xhigh",
    "max",
    "ultra",
    "persistent",
];
const PROVIDERS: [Provider; 4] = [
    Provider::OpenAi,
    Provider::Anthropic,
    Provider::Codex,
    Provider::Claude,
];

fn choices(provider: Provider) -> Vec<Value> {
    let entry =
        |id: &str, title: &str, levels: &[&str]| json!({"id":id, "title":title, "levels":levels});
    match provider {
        Provider::Codex => vec![entry("", "Авто · Codex CLI", COMMON)],
        Provider::Claude | Provider::Anthropic => {
            [("sonnet", "Sonnet"), ("opus", "Opus"), ("haiku", "Haiku")]
                .iter()
                .map(|(id, title)| {
                    if provider == Provider::Claude {
                        entry(id, &format!("Claude {title}"), ADVANCED)
                    } else {
                        entry(
                            &format!("claude-{id}-5-5"),
                            &format!("Claude {title} 5.5"),
                            ADVANCED,
                        )
                    }
                })
                .collect()
        }
        Provider::OpenAi => vec![
            entry(
                "gpt-5-mini",
                "GPT-5 mini",
                &["minimal", "low", "medium", "high"],
            ),
            entry("gpt-6.1-terra", "GPT-6.1 Terra", COMMON),
            entry(
                "gpt-6.2-sol",
                "GPT-6.2 Sol",
                &["low", "medium", "high", "xhigh"],
            ),
            entry("gpt-6.3-astra", "GPT-6.3 Astra", ADVANCED),
        ],
    }
}

fn valid_id(id: &str) -> bool {
    id.len() <= 100
        && id.as_bytes().first().is_some_and(u8::is_ascii_alphanumeric)
        && id
            .bytes()
            .all(|c| c.is_ascii_alphanumeric() || b".-_".contains(&c))
}

type Catalog = BTreeMap<String, Vec<String>>;

fn check(provider: Provider, model: &str, effort: &str, catalog: &Catalog) -> Result<()> {
    if !(valid_id(model) || provider == Provider::Codex && model.is_empty()) {
        return Err(CoreError::Assistant("Проверьте название модели.".into()));
    }
    if effort.is_empty() {
        return Ok(());
    }
    let allowed = choices(provider)
        .into_iter()
        .find(|m| m["id"] == model)
        .map(|m| {
            m["levels"]
                .as_array()
                .is_some_and(|levels| levels.iter().any(|l| l == effort))
        })
        .unwrap_or_else(|| {
            provider == Provider::Codex
                && KNOWN.contains(&effort)
                && catalog.get(model).map_or_else(
                    || COMMON.contains(&effort),
                    |levels| levels.iter().any(|level| level == effort),
                )
        });
    if !allowed {
        return Err(CoreError::Assistant(
            "Выберите доступный для этой модели уровень рассуждения.".into(),
        ));
    }
    Ok(())
}

fn codex_catalog(bytes: &[u8]) -> Result<Vec<Value>> {
    let source: Value = serde_json::from_slice(bytes).map_err(|_| invalid())?;
    let mut seen = std::collections::HashSet::new();
    let entries: Vec<_> = source["models"]
        .as_array()
        .ok_or_else(invalid)?
        .iter()
        .filter_map(|item| {
            let id = item["slug"].as_str()?;
            if !valid_id(id) || item["visibility"] != "list" || !seen.insert(id) {
                return None;
            }
            let title: String = item["display_name"]
                .as_str()
                .unwrap_or(id)
                .chars()
                .filter(|c| !c.is_control())
                .take(80)
                .collect();
            let levels: Vec<_> = KNOWN
                .iter()
                .copied()
                .filter(|&level| {
                    item["supported_reasoning_levels"]
                        .as_array()
                        .is_some_and(|values| values.iter().any(|v| v["effort"] == level))
                })
                .collect();
            Some(json!({"id":id,"title":title,"levels":levels}))
        })
        .take(256)
        .collect();
    if entries.is_empty() {
        return Err(CoreError::Assistant(
            "Codex не вернул доступные модели.".into(),
        ));
    }
    Ok(entries)
}

#[derive(Serialize, Deserialize)]
struct Choice {
    model: String,
    effort: String,
}

#[derive(Serialize, Deserialize)]
struct Saved {
    provider: Provider,
    options: BTreeMap<String, Choice>,
    // Keep only whitelisted identifiers and supported levels. Account or
    // provider details from the source catalogue never reach this file.
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    codex_levels: Catalog,
}

impl Saved {
    fn render(&self) -> Result<Value> {
        let mut options = Vec::new();
        for provider in PROVIDERS {
            let mut models = choices(provider);
            let key = serde_json::to_value(provider)?;
            let current = self.options.get(key.as_str().ok_or_else(invalid)?);
            let mut model = models[0]["id"].as_str().unwrap_or_default().to_owned();
            let mut effort = "";
            if let Some(c) = current {
                check(provider, &c.model, "", &self.codex_levels)?;
                model.clone_from(&c.model);
                // A model can lose a level after an account refresh. Keep it
                // selectable, but revert the unsupported level to Automatic.
                if check(provider, &c.model, &c.effort, &self.codex_levels).is_ok() {
                    effort = &c.effort;
                }
                // Retain a manually entered or last-used model when offline.
                if !models.iter().any(|m| m["id"] == model) {
                    let levels = if provider == Provider::Codex {
                        self.codex_levels.get(&model).map_or_else(
                            || COMMON.to_vec(),
                            |levels| {
                                KNOWN
                                    .iter()
                                    .copied()
                                    .filter(|&v| levels.iter().any(|l| l == v))
                                    .collect()
                            },
                        )
                    } else {
                        vec![]
                    };
                    models.push(json!({"id":model,"title":model,"levels":levels}));
                }
            }
            options
                .push(json!({"provider":provider,"model":model,"effort":effort,"models":models}));
        }
        Ok(json!({"provider":self.provider,"options":options}))
    }
}

fn saved(store: &Storage) -> Result<Saved> {
    let path = store.root().join("Assistant.json");
    if path.try_exists()? {
        Ok(serde_json::from_slice(&std::fs::read(&path)?)?)
    } else {
        Ok(Saved {
            provider: Provider::OpenAi,
            options: BTreeMap::new(),
            codex_levels: Catalog::new(),
        })
    }
}

pub(super) fn validate_request(
    store: &Storage,
    provider: Provider,
    model: &str,
    effort: &str,
) -> Result<()> {
    let catalog = if provider == Provider::Codex && !model.is_empty() && !effort.is_empty() {
        saved(store)?.codex_levels
    } else {
        Catalog::new()
    };
    check(provider, model, effort, &catalog)
}

fn update(store: &Storage, edit: impl FnOnce(&mut Saved) -> Result<()>) -> Result<Saved> {
    storage::private_dir(store.root())?;
    let _lock = storage::exclusive_lock(&store.root().join(".assistant.lock"))?;
    let mut saved = saved(store)?;
    edit(&mut saved)?;
    storage::private_json(&store.root().join("Assistant.json"), &saved)?;
    Ok(saved)
}

fn configure(store: &Storage, input: Value) -> Result<Value> {
    let provider = serde_json::from_value(input["provider"].clone())?;
    let key = input["provider"].as_str().ok_or_else(invalid)?.to_owned();
    let choice: Choice = serde_json::from_value(input)?;
    update(store, |saved| {
        check(provider, &choice.model, &choice.effort, &saved.codex_levels)?;
        saved.provider = provider;
        saved.options.insert(key, choice);
        Ok(())
    })?
    .render()
}

fn remember_catalog(store: &Storage, bytes: &[u8]) -> Result<Value> {
    let models = codex_catalog(bytes)?;
    update(store, |saved| {
        let mut levels = Catalog::new();
        for m in &models {
            let id = m["id"].as_str().ok_or_else(invalid)?;
            levels.insert(id.to_owned(), serde_json::from_value(m["levels"].clone())?);
        }
        saved.codex_levels = levels;
        Ok(())
    })?;
    Ok(json!({"models":models}))
}

pub(super) fn status() -> Result<bool> {
    let result = transport::codex(&["login", "status"], Duration::from_secs(10))?;
    Ok(result.success)
}

pub(crate) fn settings(store: &Storage, action: &str, input: Value) -> Result<Value> {
    match action {
        "assistant_preferences" => saved(store)?.render(),
        "assistant_configure" => configure(store, input),
        "codex_status" => Ok(json!({"signedIn":status()?})),
        "codex_login" | "codex_models" => {
            let online = action == "codex_login" || input["refresh"] == true;
            if online && input["confirmed"] != true {
                return Err(CoreError::Assistant(
                    "Подтвердите обращение к Codex.".into(),
                ));
            }
            if online && std::env::var_os("ZVUKOPIS_NO_NETWORK").is_some() {
                return Err(CoreError::Assistant("Сетевые запросы отключены.".into()));
            }
            if action == "codex_login" {
                let output = transport::codex(&["login"], Duration::from_secs(300))?;
                if !output.success || !status()? {
                    return Err(transport::login_error());
                }
                return Ok(json!({"signedIn":true}));
            }
            let args: &[&str] = if online {
                &["debug", "models"]
            } else {
                &["debug", "models", "--bundled"]
            };
            let result = transport::codex(args, Duration::from_secs(15))?;
            if !result.success {
                return Err(result.failure(Provider::Codex));
            }
            remember_catalog(store, &result.stdout)
        }
        _ => Err(CoreError::Unsupported),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn stores_only_connection_choice_and_remembers_each_provider() {
        let temp = tempfile::tempdir().unwrap();
        let store = Storage::new(temp.path());
        for (p, m, e) in [
            ("Codex CLI", "", "high"),
            ("Anthropic API", "claude-sonnet-5-5", "xhigh"),
            ("Claude Code", "opus", "max"),
            ("OpenAI API", "gpt-5-mini", "minimal"),
        ] {
            settings(
                &store,
                "assistant_configure",
                json!({"provider":p,"model":m,"effort":e,"key":"do-not-save","question":"private"}),
            )
            .unwrap();
        }
        let data = std::fs::read_to_string(temp.path().join("Assistant.json")).unwrap();
        assert!(!data.contains("do-not-save") && !data.contains("private"));
        let result = settings(&store, "assistant_preferences", Value::Null).unwrap();
        assert_eq!(result["provider"], "OpenAI API");
        let options = result["options"].as_array().unwrap();
        assert_eq!(
            options
                .iter()
                .map(|o| o["effort"].as_str().unwrap())
                .collect::<Vec<_>>(),
            ["minimal", "xhigh", "high", "max"]
        );
        for (m, e) in [
            ("bad name", "low"),
            ("gpt-5-mini", "xhigh"),
            ("gpt-5-mini", "--help"),
        ] {
            assert!(
                settings(
                    &store,
                    "assistant_configure",
                    json!({"provider":"OpenAI API","model":m,"effort":e})
                )
                .is_err()
            );
        }
        assert_eq!(
            data,
            std::fs::read_to_string(temp.path().join("Assistant.json")).unwrap()
        );
        assert!(settings(&store, "codex_login", Value::Null).is_err());
        assert!(settings(&store, "codex_models", json!({"refresh":true})).is_err());
    }
    #[test]
    fn saved_codex_catalog_limits_configure_preview_and_send() {
        let temp = tempfile::tempdir().unwrap();
        let store = Storage::new(temp.path());
        let option = |effort| json!({"provider":"Codex CLI","model":"qa","effort":effort});
        assert!(configure(&store, option("ultra")).is_err());
        remember_catalog(&store,br#"{"models":[{"slug":"qa","display_name":"private-title","visibility":"list","supported_reasoning_levels":[{"effort":"high"}]}]}"#).unwrap();
        configure(&store, option("high")).unwrap();
        let data = std::fs::read_to_string(temp.path().join("Assistant.json")).unwrap();
        assert!(!data.contains("private-title"));
        let prefs = settings(&store, "assistant_preferences", Value::Null).unwrap();
        assert_eq!(prefs["options"][2]["models"][1]["levels"], json!(["high"]));
        for effort in ["low", "ultra"] {
            assert!(configure(&store, option(effort)).is_err());
            assert!(validate_request(&store, Provider::Codex, "qa", effort).is_err());
        }
        remember_catalog(
            &store,
            br#"{"models":[{"slug":"qa","visibility":"list","supported_reasoning_levels":[]}]}"#,
        )
        .unwrap();
        let prefs = settings(&store, "assistant_preferences", Value::Null).unwrap();
        assert_eq!(prefs["options"][2]["effort"], "");
        assert_eq!(prefs["options"][2]["models"][1]["levels"], json!([]));
        assert!(configure(&store, option("high")).is_err());
        assert!(configure(&store, option("")).is_ok());
    }

    #[test]
    fn only_listed_safe_ids_and_known_levels_are_displayed() {
        let models=codex_catalog(br#"{"models":[{"slug":"a","visibility":"list","supported_reasoning_levels":[{"effort":"bad"},{"effort":"high"}]}, {"slug":"a","visibility":"list"},{"slug":"--help","visibility":"list"},{"slug":"b","visibility":"hide"}]}"#).unwrap();
        assert_eq!(
            models,
            vec![json!({"id":"a","title":"a","levels":["high"]})]
        );
    }
}
