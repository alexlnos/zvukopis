use crate::{CoreError, Result, apple_date};
use serde::{Deserialize, Serialize};
use std::collections::HashMap;
use std::path::PathBuf;
use uuid::Uuid;

pub const UNASSIGNED: &str = "Без подписи";
pub type Extra = std::collections::BTreeMap<String, serde_json::Value>;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct Project {
    pub id: Uuid,
    pub name: String,
    pub color: i32,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
pub enum Stage {
    #[default]
    #[serde(rename = "Черновик")]
    Draft,
    #[serde(rename = "В очереди")]
    Queued,
    #[serde(rename = "Подготовка звука")]
    Preparing,
    #[serde(rename = "Сжатие")]
    Encoding,
    #[serde(rename = "Проверка копии")]
    Verifying,
    #[serde(rename = "Спикеры")]
    Voices,
    #[serde(rename = "Распознавание")]
    Transcribing,
    #[serde(rename = "Готово")]
    Ready,
    #[serde(rename = "Ошибка")]
    Failed,
    #[serde(rename = "Отменено")]
    Cancelled,
}
impl Stage {
    pub fn is_working(self) -> bool {
        matches!(
            self,
            Self::Preparing | Self::Encoding | Self::Verifying | Self::Voices | Self::Transcribing
        )
    }
}

#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
pub enum SpeechModel {
    #[serde(rename = "gigaam-v4-e2e-rnnt")]
    GigaAm4,
    #[default]
    #[serde(rename = "gigaam-v3-e2e-rnnt")]
    GigaAm3,
    #[serde(rename = "whisper-small")]
    WhisperSmall,
    #[serde(rename = "whisper-large-v3-turbo")]
    WhisperTurbo,
    #[serde(rename = "pyannote-community-1")]
    Voices,
    #[serde(rename = "silero-vad-v6.3")]
    Silero63,
    #[serde(rename = "silero-vad-v6.2")]
    Silero62,
}
impl SpeechModel {
    pub fn is_speech(self) -> bool {
        !matches!(self, Self::Voices | Self::Silero62 | Self::Silero63)
    }
    pub fn is_gigaam(self) -> bool {
        matches!(self, Self::GigaAm3 | Self::GigaAm4)
    }
    pub fn title(self) -> &'static str {
        match self {
            Self::GigaAm4 => "GigaAM v4",
            Self::GigaAm3 => "GigaAM v3",
            Self::WhisperSmall => "Whisper Small",
            Self::WhisperTurbo => "Whisper Large v3 Turbo",
            Self::Voices => "Разделение по спикерам",
            Self::Silero63 => "Silero VAD 6.3",
            Self::Silero62 => "Silero VAD 6.2",
        }
    }
    pub fn filename(self) -> Option<String> {
        let suffix = if self.is_gigaam() {
            "-Q8_0"
        } else if matches!(self, Self::Silero62 | Self::Silero63) {
            "-F32"
        } else {
            "-F16"
        };
        self.is_speech()
            .then(|| format!("{}{}.gguf", self.id(), suffix))
            .or_else(|| {
                matches!(self, Self::Silero62 | Self::Silero63)
                    .then(|| format!("{}{}.gguf", self.id(), suffix))
            })
    }
    pub fn id(self) -> &'static str {
        match self {
            Self::GigaAm4 => "gigaam-v4-e2e-rnnt",
            Self::GigaAm3 => "gigaam-v3-e2e-rnnt",
            Self::WhisperSmall => "whisper-small",
            Self::WhisperTurbo => "whisper-large-v3-turbo",
            Self::Voices => "pyannote-community-1",
            Self::Silero63 => "silero-vad-v6.3",
            Self::Silero62 => "silero-vad-v6.2",
        }
    }
}

#[derive(Clone, Copy, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub enum MeetingSource {
    #[serde(rename = "Экран")]
    Display,
    #[serde(rename = "Окно")]
    Window,
    #[serde(rename = "Только звук")]
    Audio,
}

#[derive(Clone, Copy, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
pub enum Provider {
    #[default]
    #[serde(rename = "Codex CLI")]
    Codex,
    #[serde(rename = "Claude Code")]
    Claude,
    #[serde(rename = "OpenAI API")]
    OpenAi,
    #[serde(rename = "Anthropic API")]
    Anthropic,
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq, Eq)]
pub struct AssistantSettings {
    pub model: String,
    pub effort: String,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct Phrase {
    pub id: Uuid,
    pub start: f64,
    pub end: f64,
    #[serde(default)]
    pub speaker: i32,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "manualSpeaker")]
    pub manual_speaker: Option<bool>,
    pub text: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "wordStarts")]
    pub word_starts: Option<Vec<f64>>,
    #[serde(flatten)]
    pub extra: Extra,
}
impl Phrase {
    pub fn new(start: f64, end: f64, speaker: i32, text: impl Into<String>) -> Self {
        Self {
            id: Uuid::new_v4(),
            start,
            end,
            speaker,
            manual_speaker: None,
            text: text.into(),
            word_starts: None,
            extra: Extra::new(),
        }
    }
    pub fn set_text(&mut self, value: impl Into<String>) {
        let value = value.into();
        if self.text != value {
            self.text = value;
            self.word_starts = None;
        }
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq)]
pub struct Transcript {
    #[serde(default)]
    pub phrases: Vec<Phrase>,
    #[serde(default)]
    pub names: Vec<String>,
    #[serde(flatten)]
    pub extra: Extra,
}
impl Transcript {
    pub fn is_unassigned(&self, index: i32) -> bool {
        usize::try_from(index)
            .ok()
            .and_then(|i| self.names.get(i))
            .is_some_and(|name| name == UNASSIGNED)
    }
    pub fn label(&self, index: i32, masked: bool, english: bool) -> String {
        let Ok(i) = usize::try_from(index) else {
            return String::new();
        };
        if self.names.is_empty() {
            return String::new();
        }
        if self.is_unassigned(index) {
            return if english {
                "Unassigned".into()
            } else {
                UNASSIGNED.into()
            };
        }
        let fallback = if english {
            format!("Speaker {}", i + 1)
        } else {
            format!("Спикер {}", i + 1)
        };
        match self.names.get(i) {
            Some(name) if !masked && !name.is_empty() && *name != format!("Спикер {}", i + 1) => {
                name.clone()
            }
            _ => fallback,
        }
    }
    pub fn index_at(&self, seconds: f64) -> Option<usize> {
        if !seconds.is_finite() {
            return None;
        }
        let i = self.phrases.partition_point(|phrase| phrase.end <= seconds);
        (i < self.phrases.len() && self.phrases[i].start <= seconds).then_some(i)
    }
    pub fn move_boundary(
        &mut self,
        index: usize,
        start: bool,
        time: f64,
        duration: f64,
    ) -> Result<()> {
        if !time.is_finite() || !duration.is_finite() || index >= self.phrases.len() {
            return Err(CoreError::InvalidEdit("boundary"));
        }
        let current = self.phrases[index].clone();
        let minimum = if index == 0 {
            0.0
        } else {
            self.phrases[index - 1].end
        };
        let maximum = self
            .phrases
            .get(index + 1)
            .map_or(duration, |next| next.start);
        if start {
            self.phrases[index].start = time.clamp(minimum, (current.end - 0.12).max(minimum));
        } else {
            self.phrases[index].end = time.clamp((current.start + 0.12).min(maximum), maximum);
        }
        let phrase = &mut self.phrases[index];
        if phrase
            .word_starts
            .as_ref()
            .is_some_and(|times| times.iter().any(|t| *t < phrase.start || *t > phrase.end))
        {
            phrase.word_starts = None;
        }
        Ok(())
    }
    pub fn split(&mut self, time: f64) -> Result<()> {
        let i = self
            .index_at(time)
            .ok_or(CoreError::InvalidEdit("cursor outside phrase"))?;
        if time - self.phrases[i].start < 0.15 || self.phrases[i].end - time < 0.15 {
            return Err(CoreError::InvalidEdit("split too close to boundary"));
        }
        let original = self.phrases[i].clone();
        let words: Vec<&str> = original.text.split_whitespace().collect();
        if words.len() < 2 {
            return Err(CoreError::InvalidEdit("not enough words"));
        }
        let split = match &original.word_starts {
            Some(times) if times.len() == words.len() => times
                .iter()
                .take_while(|at| **at < time)
                .count()
                .clamp(1, words.len() - 1),
            _ => ((words.len() as f64 * (time - original.start) / (original.end - original.start))
                .round() as usize)
                .clamp(1, words.len() - 1),
        };
        let mut second = Phrase::new(
            time,
            original.end,
            original.speaker,
            words[split..].join(" "),
        );
        second.manual_speaker = original.manual_speaker;
        self.phrases[i].end = time;
        self.phrases[i].text = words[..split].join(" ");
        self.phrases[i].word_starts = None;
        if let Some(times) = original
            .word_starts
            .filter(|times| times.len() == words.len())
        {
            if times[..split]
                .iter()
                .all(|t| *t >= original.start && *t < time)
            {
                self.phrases[i].word_starts = Some(times[..split].to_vec());
            }
            if times[split..]
                .iter()
                .all(|t| *t >= time && *t <= original.end)
            {
                second.word_starts = Some(times[split..].to_vec());
            }
        }
        self.phrases.insert(i + 1, second);
        Ok(())
    }
    /// Set both edges as one operation; a neighbouring speaker is never trimmed.
    pub fn retime(&mut self, index: usize, start: f64, end: f64, duration: f64) -> Result<()> {
        if index >= self.phrases.len()
            || ![start, end, duration].iter().all(|v| v.is_finite())
            || start < 0.0
            || end > duration
            || end - start < 0.12 - 1e-9
            || (index > 0 && self.phrases[index - 1].end > start)
            || self.phrases.get(index + 1).is_some_and(|p| p.start < end)
        {
            return Err(CoreError::InvalidEdit("phrase boundaries"));
        }
        let p = &mut self.phrases[index];
        p.start = start;
        p.end = end;
        if p.word_starts
            .as_ref()
            .is_some_and(|times| times.iter().any(|t| *t < start || *t >= end))
        {
            p.word_starts = None;
        }
        Ok(())
    }
    pub fn merge(&mut self, range: std::ops::Range<usize>) -> bool {
        if range.start >= self.phrases.len() || range.end > self.phrases.len() || range.len() < 2 {
            return false;
        }
        let parts = &self.phrases[range.clone()];
        let mut first = parts[0].clone();
        first.end = parts[parts.len() - 1].end;
        if parts
            .iter()
            .any(|p| p.manual_speaker == Some(true) || p.speaker != first.speaker)
        {
            first.manual_speaker = Some(true);
        }
        first.text = parts
            .iter()
            .map(|p| p.text.as_str())
            .collect::<Vec<_>>()
            .join(" ");
        let timings: Option<Vec<&Vec<f64>>> =
            parts.iter().map(|p| p.word_starts.as_ref()).collect();
        first.word_starts = timings.map(|rows| rows.into_iter().flatten().copied().collect());
        self.phrases.splice(range, [first]);
        true
    }
    pub fn merge_speaker(&mut self, source: i32, target: i32, manual: bool) -> Option<usize> {
        if source == target || source < 0 || target < 0 {
            return None;
        }
        let (source, target) = (source as usize, target as usize);
        if source >= self.names.len()
            || target >= self.names.len()
            || self
                .phrases
                .iter()
                .any(|p| p.speaker < 0 || p.speaker as usize >= self.names.len())
        {
            return None;
        }
        let custom = |i: usize| {
            let name = &self.names[i];
            (!name.is_empty() && name != UNASSIGNED && *name != format!("Спикер {}", i + 1))
                .then_some(name.clone())
        };
        let name = custom(target).or_else(|| custom(source));
        let destination = if target > source { target - 1 } else { target };
        for phrase in &mut self.phrases {
            let old = phrase.speaker as usize;
            if manual && (old == source || old == target) {
                phrase.manual_speaker = Some(true);
            }
            phrase.speaker = if old == source {
                destination
            } else if old > source {
                old - 1
            } else {
                old
            } as i32;
        }
        for i in source + 1..self.names.len() {
            if self.names[i] == format!("Спикер {}", i + 1) {
                self.names[i] = format!("Спикер {}", i);
            }
        }
        self.names.remove(source);
        self.names[destination] = name.unwrap_or_else(|| format!("Спикер {}", destination + 1));
        Some(destination)
    }
    pub fn remove_empty_unassigned(&mut self) {
        if let Some(index) = self.names.iter().position(|name| name == UNASSIGNED)
            && self.names.len() > 1
            && !self.phrases.iter().any(|p| p.speaker == index as i32)
        {
            self.merge_speaker(index as i32, if index == 0 { 1 } else { 0 }, false);
        }
    }
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct FileIdentity {
    pub volume: u64,
    pub inode: u64,
    pub size: i64,
    #[serde(with = "apple_date")]
    pub modified: f64,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct MediaInfo {
    pub filename: String,
    pub video: bool,
    pub duration: f64,
    pub compressed: bool,
    #[serde(rename = "extraTracks")]
    pub extra_tracks: bool,
    pub original: FileIdentity,
    pub copy: FileIdentity,
    #[serde(rename = "originalDigest")]
    pub original_digest: String,
    #[serde(rename = "copyDigest")]
    pub copy_digest: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "standardMP4")]
    pub standard_mp4: Option<bool>,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct TaskItem {
    pub what: String,
    pub who: String,
    pub when: String,
    #[serde(flatten)]
    pub extra: Extra,
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct SourceNote {
    pub kind: String,
    pub index: i32,
    pub explanation: String,
    #[serde(rename = "phraseIDs")]
    pub phrase_ids: Vec<Uuid>,
    #[serde(flatten)]
    pub extra: Extra,
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct Minutes {
    pub summary: String,
    pub decisions: Vec<String>,
    pub tasks: Vec<TaskItem>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider: Option<Provider>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub settings: Option<AssistantSettings>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub notes: Option<Vec<SourceNote>>,
    #[serde(flatten)]
    pub extra: Extra,
}
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct ChatExchange {
    pub id: Uuid,
    pub question: String,
    pub answer: String,
    #[serde(rename = "phraseIDs")]
    pub phrase_ids: Vec<Uuid>,
    pub provider: Provider,
    pub settings: AssistantSettings,
    pub masked: bool,
    #[serde(rename = "transcriptKey")]
    pub transcript_key: String,
    #[serde(flatten)]
    pub extra: Extra,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq)]
pub struct Recording {
    pub id: Uuid,
    pub title: String,
    #[serde(with = "apple_date")]
    pub created: f64,
    #[serde(
        default,
        with = "apple_date::optional",
        skip_serializing_if = "Option::is_none"
    )]
    #[serde(rename = "fileCreated")]
    pub file_created: Option<f64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub favorite: Option<bool>,
    #[serde(with = "crate::source")]
    pub source: PathBuf,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "projectID")]
    pub project_id: Option<Uuid>,
    pub model: SpeechModel,
    pub language: String,
    pub diarize: bool,
    #[serde(rename = "wantsMinutes")]
    pub wants_minutes: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "speakerCount")]
    pub speaker_count: Option<i32>,
    #[serde(default)]
    pub status: Stage,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub failure: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub media: Option<MediaInfo>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub capture: Option<MeetingSource>,
    #[serde(default)]
    pub transcript: Transcript,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub minutes: Option<Minutes>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chat: Option<Vec<ChatExchange>>,
    #[serde(default)]
    #[serde(rename = "minutesStale")]
    pub minutes_stale: bool,
    #[serde(default)]
    #[serde(rename = "originalMoved")]
    pub original_moved: bool,
    #[serde(flatten)]
    pub extra: Extra,
}
impl Recording {
    pub fn new(source: PathBuf) -> Self {
        let title = source
            .file_stem()
            .and_then(|s| s.to_str())
            .unwrap_or("")
            .to_owned();
        let now = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs_f64();
        Self {
            id: Uuid::new_v4(),
            title,
            created: now,
            file_created: None,
            favorite: None,
            source,
            project_id: None,
            model: SpeechModel::default(),
            language: "ru".into(),
            diarize: false,
            wants_minutes: false,
            speaker_count: None,
            status: Stage::Draft,
            failure: None,
            media: None,
            capture: None,
            transcript: Transcript::default(),
            minutes: None,
            chat: None,
            minutes_stale: false,
            original_moved: false,
            extra: Extra::new(),
        }
    }
    pub fn matches(&self, query: &str) -> bool {
        let query = query.to_lowercase();
        query.is_empty()
            || self.title.to_lowercase().contains(&query)
            || self
                .transcript
                .phrases
                .iter()
                .any(|p| p.text.to_lowercase().contains(&query))
    }
}

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq)]
pub struct Library {
    #[serde(default)]
    pub projects: Vec<Project>,
    #[serde(default)]
    pub recordings: Vec<Recording>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "selectedModel")]
    pub selected_model: Option<SpeechModel>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "hasSeenGigaAM4")]
    pub has_seen_giga_am4: Option<bool>,
    #[serde(default)]
    pub provider: Provider,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    #[serde(rename = "assistantSettings")]
    pub assistant_settings: Option<HashMap<String, AssistantSettings>>,
    #[serde(default)]
    pub initialized: bool,
    #[serde(flatten)]
    pub extra: Extra,
}
