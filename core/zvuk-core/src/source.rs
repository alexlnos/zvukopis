//! `Library.json` uses Foundation file URLs. Accept older native paths at the
//! boundary, but never turn an untrusted URL into a network filesystem access.
use serde::{Deserialize, Deserializer, Serialize, Serializer};
use std::path::{Path, PathBuf};
use url::Url;

fn unc(path: &str) -> bool {
    path.starts_with("//") || path.starts_with(r"\\")
}

pub fn local_path(raw: &str) -> Option<PathBuf> {
    if raw.is_empty() || raw.contains('\0') || unc(raw) {
        return None;
    }
    if !raw
        .get(..5)
        .is_some_and(|s| s.eq_ignore_ascii_case("file:"))
    {
        return (!raw.contains("://")).then(|| PathBuf::from(raw));
    }
    let url = Url::parse(raw).ok()?;
    if raw[5..].starts_with("////")
        || unc(url.path())
        || url.host_str().is_some()
        || url.query().is_some()
        || url.fragment().is_some()
    {
        return None;
    }
    let path = url.to_file_path().ok()?;
    let text = path.to_str()?;
    (path.is_absolute() && !unc(text) && !text.contains('\0')).then_some(path)
}

pub fn serialize<S: Serializer>(source: &Path, serializer: S) -> Result<S::Ok, S::Error> {
    if source.is_absolute() {
        let url = Url::from_file_path(source)
            .map_err(|_| serde::ser::Error::custom("invalid file URL"))?;
        url.as_str().serialize(serializer)
    } else {
        source.serialize(serializer)
    }
}

pub fn deserialize<'de, D: Deserializer<'de>>(deserializer: D) -> Result<PathBuf, D::Error> {
    let raw = String::deserialize(deserializer)?;
    // Keep foreign URLs intact for viewing/exporting an existing transcript.
    // Re-check locality before opening a source for recognition.
    Ok(local_path(&raw).unwrap_or_else(|| PathBuf::from(raw)))
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn local_file_urls_and_legacy_paths() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("разговор #1 %?.mp3");
        let url = Url::from_file_path(&path).unwrap();
        assert_eq!(local_path(url.as_str()).unwrap(), path);
        assert_eq!(local_path(path.to_str().unwrap()).unwrap(), path);
        for value in [
            "file://server/share/x",
            "file:////server/x",
            "https://site/x",
            r"\\server\share\x",
            "file:///x%00y",
        ] {
            assert!(local_path(value).is_none(), "{value}");
        }
    }
}
