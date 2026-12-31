//! Shared product rules. Native shells own windows, playback, capture,
//! permissions, secret stores and OS lifecycle; this crate owns persisted
//! state and deterministic transformations. No UI framework is linked here.

#[cfg(feature = "asr")]
pub mod asr;
#[cfg(feature = "diarization-cpu")]
mod assistant;
#[cfg(feature = "asr")]
pub mod capture;
#[cfg(feature = "diarization-cpu")]
mod copies;
#[cfg(feature = "diarization-cpu")]
pub mod desktop;
pub mod export;
pub mod library;
pub mod media;
#[cfg(feature = "asr")]
pub mod models;
#[cfg(feature = "asr")]
mod silero63;
pub mod source;
#[cfg(feature = "diarization-cpu")]
pub mod speakers;
pub mod speech;
pub mod storage;
#[cfg(feature = "diarization-cpu")]
pub mod studio;
pub mod timing;

pub use export::{ExportFormat, ExportOptions};
pub use library::*;
pub use storage::Storage;

/// Returned across every language boundary. User-visible localization belongs
/// in the shell; a stable code lets it translate without matching prose.
#[derive(Debug, thiserror::Error)]
pub enum CoreError {
    #[error("{0}")]
    Assistant(String),
    #[error("invalid argument: {0}")]
    InvalidArgument(&'static str),
    #[error("invalid transcript operation: {0}")]
    InvalidEdit(&'static str),
    #[error("I/O failed")]
    Io(#[from] std::io::Error),
    #[error("invalid library data")]
    InvalidData(#[from] serde_json::Error),
    #[error("Медиатека изменилась в другом окне. Откройте её заново перед сохранением.")]
    StaleLibrary,
    #[error("Оригинал или копия изменились. Операция отменена.")]
    MediaChanged,
    #[error("Новая копия не стала меньше. Оставили прежнюю.")]
    CopyNotSmaller,
    #[error("Файл модели не прошёл проверку. Переустановите модель.")]
    InvalidModel,
    #[error("Загрузка отменена.")]
    DownloadCancelled,
    #[error("Не удалось скачать модель. Проверьте подключение и повторите попытку.")]
    DownloadFailed,
    #[error("В разделе «Модели» скачайте «Разделение по спикерам».")]
    SpeakerModelMissing,
    #[error("Не удалось определить спикеров. Проверьте, что в записи слышна речь.")]
    NoSpeakers,
    #[error(
        "Введите имя длиной от 1 до 100 символов. Не используйте служебные имена и управляющие символы."
    )]
    InvalidVoiceName,
    #[error("Такое имя уже есть. Уточните имя или фамилию.")]
    DuplicateVoiceName,
    #[error("media tool failed with status {0}")]
    MediaTool(i32),
    #[error("speech recognition failed: {0}")]
    Recognition(String),
    #[error("operation is not supported by this platform adapter")]
    Unsupported,
}

pub type Result<T> = std::result::Result<T, CoreError>;

/// Seconds in Foundation's reference-date representation used by Library.json.
/// The same representation is used on Unix and Windows for import/export.
pub mod apple_date {
    use serde::{Deserialize, Deserializer, Serialize, Serializer};

    const OFFSET: f64 = 978_307_200.0;

    pub fn serialize<S>(seconds: &f64, serializer: S) -> Result<S::Ok, S::Error>
    where
        S: Serializer,
    {
        if !seconds.is_finite() {
            return Err(serde::ser::Error::custom("non-finite date"));
        }
        (seconds - OFFSET).serialize(serializer)
    }
    pub fn deserialize<'de, D>(deserializer: D) -> Result<f64, D::Error>
    where
        D: Deserializer<'de>,
    {
        let seconds = f64::deserialize(deserializer)?;
        if !seconds.is_finite() {
            return Err(serde::de::Error::custom("non-finite date"));
        }
        Ok(seconds + OFFSET)
    }
    pub mod optional {
        use serde::{Deserialize, Deserializer, Serializer};
        pub fn serialize<S>(value: &Option<f64>, serializer: S) -> Result<S::Ok, S::Error>
        where
            S: Serializer,
        {
            match value {
                Some(seconds) if seconds.is_finite() => {
                    serializer.serialize_some(&(seconds - super::OFFSET))
                }
                Some(_) => Err(serde::ser::Error::custom("non-finite date")),
                None => serializer.serialize_none(),
            }
        }
        pub fn deserialize<'de, D>(deserializer: D) -> Result<Option<f64>, D::Error>
        where
            D: Deserializer<'de>,
        {
            let value = Option::<f64>::deserialize(deserializer)?;
            match value {
                Some(seconds) if seconds.is_finite() => Ok(Some(seconds + super::OFFSET)),
                Some(_) => Err(serde::de::Error::custom("non-finite date")),
                None => Ok(None),
            }
        }
    }
}
