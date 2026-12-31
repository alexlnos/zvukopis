use crate::{Recording, Result};
use regex::Regex;
use std::sync::OnceLock;

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum ExportFormat {
    #[default]
    Txt,
    Srt,
    Vtt,
    Json,
}
impl ExportFormat {
    pub fn timed(self) -> bool {
        matches!(self, Self::Srt | Self::Vtt)
    }
}
#[derive(Clone, Debug)]
pub struct ExportOptions {
    pub format: ExportFormat,
    pub speakers: bool,
    pub timecodes: bool,
    pub clean: bool,
    pub english: bool,
}
impl Default for ExportOptions {
    fn default() -> Self {
        Self {
            format: ExportFormat::Txt,
            speakers: true,
            timecodes: true,
            clean: false,
            english: false,
        }
    }
}
impl ExportOptions {
    pub fn render(&self, record: &Recording) -> Result<String> {
        let filler = FILLER
            .get_or_init(|| Regex::new(r"(?iu)(?:ну|как\s+бы|э[э-]+|м[м-]{2,})[, ]*").unwrap());
        let mut parts = Vec::new();
        let mut segments = Vec::new();
        for phrase in &record.transcript.phrases {
            let plain = phrase.text.split_whitespace().collect::<Vec<_>>().join(" ");
            let body = if self.clean {
                clean_filler(&plain, filler)
            } else {
                plain
            };
            if body.is_empty() {
                continue;
            }
            let name = if self.speakers {
                record
                    .transcript
                    .label(phrase.speaker, false, self.english)
                    .replace(['\r', '\n'], " ")
            } else {
                String::new()
            };
            let said = if name.is_empty() {
                body.clone()
            } else {
                format!("{name}: {body}")
            };
            match self.format {
                ExportFormat::Txt => parts.push(format!(
                    "{}{}",
                    if self.timecodes {
                        format!("[{}] ", clock(phrase.start, false))
                    } else {
                        String::new()
                    },
                    said
                )),
                ExportFormat::Srt | ExportFormat::Vtt => {
                    let safe = said
                        .replace('&', "&amp;")
                        .replace('<', "&lt;")
                        .replace('>', "&gt;");
                    let number = if self.format == ExportFormat::Srt {
                        format!("{}\n", parts.len() + 1)
                    } else {
                        String::new()
                    };
                    let separator = if self.format == ExportFormat::Srt {
                        ','
                    } else {
                        '.'
                    };
                    parts.push(format!(
                        "{number}{} --> {}\n{safe}",
                        clock(phrase.start, true).replace('.', &separator.to_string()),
                        clock(phrase.end, true).replace('.', &separator.to_string())
                    ));
                }
                ExportFormat::Json => {
                    let mut object = serde_json::Map::new();
                    object.insert("i".into(), segments.len().into());
                    object.insert("text".into(), body.into());
                    if self.timecodes {
                        object.insert(
                            "start_ms".into(),
                            (phrase.start * 1000.0).round().max(0.0).into(),
                        );
                        object.insert(
                            "end_ms".into(),
                            (phrase.end * 1000.0).round().max(0.0).into(),
                        );
                    }
                    if !name.is_empty() && !record.transcript.is_unassigned(phrase.speaker) {
                        object.insert("speaker".into(), format!("S{}", phrase.speaker + 1).into());
                        object.insert("speaker_name".into(), name.into());
                    }
                    segments.push(object);
                }
            }
        }
        if self.format == ExportFormat::Json {
            return Ok(serde_json::to_string_pretty(&serde_json::json!({
                "version":1,"duration_ms":(record.media.as_ref().map_or(0.0, |m|m.duration)*1000.0).round(),
                "language":record.language,"model":record.model.title(),"segments":segments
            }))?);
        }
        Ok(format!(
            "{}{}\n",
            if self.format == ExportFormat::Vtt {
                "WEBVTT\n\n"
            } else {
                ""
            },
            parts.join(if self.format.timed() { "\n\n" } else { "\n" })
        ))
    }
}
static FILLER: OnceLock<Regex> = OnceLock::new();

fn clean_filler(text: &str, pattern: &Regex) -> String {
    let boundary = |c: Option<char>| c.is_none_or(|c| !(c.is_alphabetic() || c.is_numeric()));
    let terminal = |c: Option<char>| c.is_none_or(|c| !(c.is_alphabetic() || c.is_numeric()));
    let mut result = String::new();
    let mut cursor = 0;
    for found in pattern.find_iter(text) {
        let before = text[..found.start()].chars().next_back();
        let end = found.start() + found.as_str().trim_end_matches([',', ' ']).len();
        let after = text[end..].chars().next();
        if boundary(before) && terminal(after) {
            result.push_str(&text[cursor..found.start()]);
            cursor = found.end();
        }
    }
    result.push_str(&text[cursor..]);
    result.trim().to_owned()
}

pub fn clock(seconds: f64, milliseconds: bool) -> String {
    let total = (seconds.max(0.0) * 1000.0).round() as u64;
    let seconds = total / 1000;
    let prefix = if milliseconds || seconds >= 3600 {
        format!("{:02}:", seconds / 3600)
    } else {
        String::new()
    };
    format!(
        "{prefix}{:02}:{:02}{}",
        seconds / 60 % 60,
        seconds % 60,
        if milliseconds {
            format!(".{:03}", total % 1000)
        } else {
            String::new()
        }
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{Phrase, Transcript};
    fn sample() -> Recording {
        let mut r = Recording::new("demo.m4a".into());
        r.transcript = Transcript {
            phrases: vec![
                Phrase::new(0.0, 4.0, 0, "Ну, давайте проверим текст."),
                Phrase::new(4.5, 8.0, 1, "Хорошо."),
            ],
            names: vec!["Анна".into(), "Олег".into()],
            ..Default::default()
        };
        r
    }
    #[test]
    fn exports_match_native_rules() {
        let r = sample();
        let pattern = FILLER
            .get_or_init(|| Regex::new(r"(?iu)(?:ну|как\s+бы|э[э-]+|м[м-]{2,})[, ]*").unwrap());
        for text in [
            "Нужен план",
            "Как быстро успеем?",
            "В минуту времени",
            "нуля 2",
        ] {
            assert_eq!(clean_filler(text, pattern), text);
        }
        assert_eq!(
            clean_filler("Ну, как бы, нужен план", pattern),
            "нужен план"
        );
        assert_eq!(
            clean_filler("Ну, давайте проверим текст.", pattern),
            "давайте проверим текст."
        );
        let mut options = ExportOptions {
            clean: true,
            timecodes: false,
            ..Default::default()
        };
        assert_eq!(
            options.render(&r).unwrap(),
            "Анна: давайте проверим текст.\nОлег: Хорошо.\n"
        );
        options.format = ExportFormat::Srt;
        assert!(
            options
                .render(&r)
                .unwrap()
                .contains("00:00:04,500 --> 00:00:08,000")
        );
        options.format = ExportFormat::Vtt;
        assert!(
            options
                .render(&r)
                .unwrap()
                .starts_with("WEBVTT\n\n00:00:00.000")
        );
        options.format = ExportFormat::Json;
        options.speakers = false;
        let json = options.render(&r).unwrap();
        assert!(!json.contains("Анна"));
        assert!(!json.contains("start_ms"));
    }
    #[test]
    fn unknown_is_not_participant() {
        let mut r = sample();
        r.transcript.names.push(crate::UNASSIGNED.into());
        r.transcript.phrases[0].speaker = 2;
        let pattern = FILLER
            .get_or_init(|| Regex::new(r"(?iu)(?:ну|как\s+бы|э[э-]+|м[м-]{2,})[, ]*").unwrap());
        assert_eq!(
            clean_filler("Ну, давайте проверим текст.", pattern),
            "давайте проверим текст."
        );
        let options = ExportOptions {
            format: ExportFormat::Json,
            ..Default::default()
        };
        assert!(!options.render(&r).unwrap().contains("S3"));
    }
}
