use crate::export::clock;
use crate::{Provider, Recording, Transcript};
use sha2::{Digest, Sha256};
use std::collections::HashSet;
use uuid::Uuid;

pub const CHUNK_BYTES: usize = 72_000;

/// Pure request construction: no network, subprocess or secret access.
/// The shell shows this exact preview and sends only after explicit approval.
#[derive(Clone, Debug)]
pub struct AssistantRequest {
    pub recording_id: Uuid,
    pub provider: Provider,
    pub masked: bool,
    pub english: bool,
    pub text: String,
    pub source_ids: Vec<Uuid>,
    pub question: Option<String>,
    pub transcript_key: String,
    pub conversation: String,
}
impl AssistantRequest {
    pub fn new(
        recording: &Recording,
        provider: Provider,
        masked: bool,
        question: Option<String>,
        english: bool,
    ) -> Self {
        let source_ids = recording
            .transcript
            .phrases
            .iter()
            .map(|p| p.id)
            .collect::<Vec<_>>();
        let text = recording
            .transcript
            .phrases
            .iter()
            .enumerate()
            .map(|(i, phrase)| {
                let speaker = if recording.transcript.names.is_empty() {
                    String::new()
                } else {
                    format!(
                        "{}: ",
                        recording.transcript.label(phrase.speaker, masked, english)
                    )
                };
                format!(
                    "#{} [{}] {}{}",
                    i + 1,
                    clock(phrase.start, false),
                    speaker,
                    phrase.text.replace(['\r', '\n'], " ")
                )
            })
            .collect::<Vec<_>>()
            .join("\n");
        let transcript_key = base64_sha256(text.as_bytes());
        let question = question.map(|q| q.trim().to_owned());
        let conversation = if question.is_some() {
            recording
                .chat
                .as_deref()
                .unwrap_or(&[])
                .iter()
                .rev()
                .take_while(|entry| {
                    entry.provider == provider
                        && entry.masked == masked
                        && entry.transcript_key == transcript_key
                })
                .take(3)
                .collect::<Vec<_>>()
                .into_iter()
                .rev()
                .map(|entry| {
                    let (question, answer): (String, String) = (
                        entry.question.chars().take(1500).collect(),
                        entry.answer.chars().take(3000).collect(),
                    );
                    if english {
                        format!("Question: {question}\nAnswer: {answer}")
                    } else {
                        format!("Вопрос: {question}\nОтвет: {answer}")
                    }
                })
                .collect::<Vec<_>>()
                .join("\n")
        } else {
            String::new()
        };
        Self {
            recording_id: recording.id,
            provider,
            masked,
            english,
            text,
            source_ids,
            question,
            transcript_key,
            conversation,
        }
    }
    pub fn payload(&self, chunk: &str) -> String {
        let Some(question) = &self.question else {
            return chunk.to_owned();
        };
        let context = if self.conversation.is_empty() {
            String::new()
        } else if self.english {
            format!("Recent messages:\n{}\n\n", self.conversation)
        } else {
            format!("Последние сообщения:\n{}\n\n", self.conversation)
        };
        if self.english {
            format!("User question: {question}\n\n{context}Transcript:\n{chunk}")
        } else {
            format!("Вопрос пользователя: {question}\n\n{context}Расшифровка:\n{chunk}")
        }
    }
    pub fn preview(&self) -> String {
        self.payload(&self.text)
    }
    pub fn chunks(&self) -> Vec<String> {
        chunk_transcript(&self.text)
    }
    pub fn references(&self, numbers: &[usize], chunk: &str) -> Vec<Uuid> {
        let valid = chunk
            .lines()
            .filter_map(|line| {
                line.strip_prefix('#')?
                    .split_once(' ')?
                    .0
                    .parse::<usize>()
                    .ok()
            })
            .collect::<HashSet<_>>();
        let mut used = HashSet::new();
        numbers
            .iter()
            .copied()
            .filter(|&n| {
                n > 0 && n <= self.source_ids.len() && valid.contains(&n) && used.insert(n)
            })
            .map(|n| self.source_ids[n - 1])
            .collect()
    }
}

pub fn chunk_transcript(text: &str) -> Vec<String> {
    let mut result = Vec::new();
    let mut part = String::new();
    for line in text.split('\n') {
        if !part.is_empty() && part.len() + 1 + line.len() > CHUNK_BYTES {
            result.push(std::mem::take(&mut part));
        }
        let mut rest = line.to_owned();
        while rest.len() > CHUNK_BYTES {
            let mut end = 16_000.min(rest.len());
            while !rest.is_char_boundary(end) {
                end -= 1;
            }
            result.push(rest[..end].to_owned());
            rest = rest[end..].to_owned();
            if let Some(close) = line.find(']') {
                let prefix = line[..=close].chars().take(80).collect::<String>();
                rest = format!("{prefix} {rest}");
            }
        }
        if !part.is_empty() {
            part.push('\n');
        }
        part.push_str(&rest);
    }
    if !part.is_empty() {
        result.push(part);
    }
    result
}

fn base64_sha256(data: &[u8]) -> String {
    const TABLE: &[u8; 64] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    let digest = Sha256::digest(data);
    let mut out = String::with_capacity(44);
    for group in digest.chunks(3) {
        let n = ((group[0] as u32) << 16)
            | ((group.get(1).copied().unwrap_or(0) as u32) << 8)
            | group.get(2).copied().unwrap_or(0) as u32;
        out.push(TABLE[((n >> 18) & 63) as usize] as char);
        out.push(TABLE[((n >> 12) & 63) as usize] as char);
        out.push(if group.len() > 1 {
            TABLE[((n >> 6) & 63) as usize] as char
        } else {
            '='
        });
        out.push(if group.len() > 2 {
            TABLE[(n & 63) as usize] as char
        } else {
            '='
        });
    }
    out
}

pub fn transcript_for_protocol(transcript: &Transcript, masked: bool, english: bool) -> String {
    transcript
        .phrases
        .iter()
        .map(|p| {
            let prefix = if transcript.names.is_empty() {
                String::new()
            } else {
                format!("{}: ", transcript.label(p.speaker, masked, english))
            };
            format!("[{}] {prefix}{}", clock(p.start, false), p.text)
        })
        .collect::<Vec<_>>()
        .join("\n")
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{AssistantSettings, ChatExchange, Phrase, Provider};
    #[test]
    fn chunks_never_split_utf8_and_are_bounded() {
        let text = format!("#1 [00:00] {}", "я".repeat(40_000));
        let chunks = chunk_transcript(&text);
        assert!(chunks.len() > 1);
        assert!(chunks.iter().all(|c| c.len() <= CHUNK_BYTES));
        assert!(chunks[1].starts_with("#1 [00:00]"));
    }
    #[test]
    fn citations_must_be_in_sent_chunk() {
        let mut r = Recording::new("demo".into());
        r.transcript.phrases = vec![
            Phrase::new(0.0, 1.0, 0, "One"),
            Phrase::new(1.0, 2.0, 0, "Two"),
        ];
        let request = AssistantRequest::new(&r, Provider::Codex, false, None, false);
        assert_eq!(request.references(&[1, 2, 1], "#1 [00:00] One").len(), 1);
        assert!(request.references(&[2], "#1 [00:00] One").is_empty());
    }
    #[test]
    fn chat_history_does_not_cross_text_edits() {
        let mut r = Recording::new("demo".into());
        r.transcript.phrases = vec![Phrase::new(0.0, 1.0, 0, "One")];
        let first = AssistantRequest::new(&r, Provider::Codex, false, None, false);
        r.chat = Some(vec![ChatExchange {
            id: Uuid::new_v4(),
            question: "Q".into(),
            answer: "A".into(),
            phrase_ids: vec![],
            provider: Provider::Codex,
            settings: AssistantSettings::default(),
            masked: false,
            transcript_key: first.transcript_key,
            extra: Default::default(),
        }]);
        assert!(
            AssistantRequest::new(&r, Provider::Anthropic, false, Some("Next".into()), false)
                .conversation
                .is_empty()
        );
        assert!(
            !AssistantRequest::new(&r, Provider::Codex, false, Some("Next".into()), false)
                .conversation
                .is_empty()
        );
        r.transcript.phrases[0].set_text("Changed");
        assert!(
            AssistantRequest::new(&r, Provider::Codex, false, Some("Next".into()), false)
                .conversation
                .is_empty()
        );
    }
}
