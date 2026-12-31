//! Opt-in, offline speaker analysis of an existing managed recording.
//! Never rewrite the transcript text, IDs, boundaries or word timings.
use crate::{CoreError, Recording, Result, Storage, Transcript, UNASSIGNED};
use speakrs::{ExecutionMode, OwnedDiarizationPipeline};
use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

// Native CPU assets for speakrs 0.8.1. No network feature in the inference
// library: only the explicit catalog download may fetch these nine files.
const REV: &str = "67f963b6a1d94fcd4678948237b3cc8bd69bf1d8";
const FILES: &[(&str, u64, &str)] = &[
    (
        "segmentation-3.0.safetensors",
        5_897_576,
        "88e7883cf56f679170e162419efddf970f929915281ebce80e351c42b5a7115d",
    ),
    (
        "wespeaker-multimask-tail.safetensors",
        26_527_656,
        "b97b090ceebcf10924732ad4552a2d867d76d38dcc1409a13687a6ba71ff1ef3",
    ),
    (
        "wespeaker-voxceleb-resnet34.min_num_samples.txt",
        4,
        "e4df891c484d7abb985dadf539fa1883a646dab6337af5cae4159c587b7050cc",
    ),
    (
        "plda_lda.npy",
        131_200,
        "e20c9b012bebd1aabda5a38a127e63a43cf35debdc502715fc143e2fb6bc3c4b",
    ),
    (
        "plda_mean1.npy",
        2_176,
        "e424c0c352182aa8e0f555dec1f3b30e29a20b9ed6b25d339f112af92e51e36f",
    ),
    (
        "plda_mean2.npy",
        640,
        "6f6fb708a2037197b5b84ffeaa8f140cb878088fbecd6ab042ad26a7691bd2cf",
    ),
    (
        "plda_mu.npy",
        1_152,
        "d286d48acf99bbc1ed1502fed0a3e361ae5626ce1870c8be9f7397c5e47886c6",
    ),
    (
        "plda_psi.npy",
        1_152,
        "d7128c9ed2f28a9781971805131129f077c04f948e2df12e52dcdb99f2b4e5f5",
    ),
    (
        "plda_tr.npy",
        131_200,
        "e700b68cb319de3fafb5fa093eb9222c23c447084741f8d3a533640d425510ee",
    ),
];

fn directory(storage: &Storage) -> PathBuf {
    storage.models().join(format!("speakrs-{REV}"))
}

pub(crate) fn size() -> u64 {
    FILES.iter().map(|file| file.1).sum()
}

fn valid(path: &Path, len: u64, digest: &str) -> bool {
    path.symlink_metadata()
        .is_ok_and(|m| m.is_file() && m.len() == len)
        && Storage::checksum(path).is_ok_and(|s| s == digest)
}

pub fn verified(storage: &Storage) -> bool {
    let dir = directory(storage);
    dir.symlink_metadata().is_ok_and(|m| m.is_dir())
        && FILES
            .iter()
            .all(|&(name, len, hash)| valid(&dir.join(name), len, hash))
}

pub(crate) fn remove(storage: &Storage) -> Result<()> {
    let _lock = crate::storage::exclusive_lock(&storage.models().join(".speakers.lock"))?;
    if !verified(storage) {
        return Err(CoreError::InvalidModel);
    }
    let folder = directory(storage);
    for &(name, _, _) in FILES {
        std::fs::remove_file(folder.join(name))?;
    }
    // Folders may also contain user files. Never recursively delete them.
    let _ = std::fs::remove_dir(folder);
    Ok(())
}

pub(crate) fn install(storage: &Storage, mut progress: impl FnMut(u64, u64) -> bool) -> Result<()> {
    crate::storage::private_dir(&storage.models())?;
    let staging = tempfile::Builder::new()
        .prefix(".speakers-")
        .tempdir_in(storage.models())?;
    let total = size();
    let mut done = 0;
    for &(name, len, hash) in FILES {
        if !progress(done, total) {
            return Err(CoreError::DownloadCancelled);
        }
        let url = format!("https://huggingface.co/avencera/speakrs-models/resolve/{REV}/{name}");
        let path = staging.path().join(name);
        let file = std::fs::File::create_new(&path)?;
        crate::models::fetch(&url, &path, len, &mut |n, _| progress(done + n, total))?;
        if !valid(&path, len, hash) {
            return Err(CoreError::InvalidModel);
        }
        file.sync_all()?;
        done += len;
    }
    if !progress(done, total) {
        return Err(CoreError::DownloadCancelled);
    }
    let destination = directory(storage);
    let _lock = crate::storage::exclusive_lock(&storage.models().join(".speakers.lock"))?;
    if !destination.try_exists()? {
        std::fs::rename(staging.path(), destination)?;
    } else {
        // Repair only damaged members of this revision. Never remove other files.
        if !destination.symlink_metadata()?.is_dir() {
            return Err(CoreError::InvalidModel);
        }
        for &(name, len, hash) in FILES {
            let file = destination.join(name);
            if !valid(&file, len, hash) {
                crate::storage::atomic_replace(&staging.path().join(name), &file)?;
            }
        }
    }
    Ok(())
}

#[derive(Debug, serde::Serialize, serde::Deserialize)]
pub struct SpeakerPlan {
    pub names: Vec<String>,
    pub speakers: Vec<i32>,
}

pub fn analyze(storage: &Storage, record: &Recording) -> Result<SpeakerPlan> {
    let mut analysis = detect(storage, record)?;
    analysis.limit(record.speaker_count)?;
    assign(&record.transcript, &analysis.turns)
}

type Turn = (f64, f64, String);

struct Analysis {
    turns: Vec<Turn>,
    features: BTreeMap<String, Vec<f32>>,
}

fn detect(storage: &Storage, record: &Recording) -> Result<Analysis> {
    if !verified(storage) {
        return Err(CoreError::SpeakerModelMissing);
    }
    let path = storage
        .copy(record)
        .filter(|p| p.is_file())
        .ok_or(CoreError::InvalidArgument("missing managed media"))?;
    let media = record.media.as_ref().ok_or(CoreError::NoSpeakers)?;
    if Storage::checksum(&path)? != media.copy_digest {
        return Err(CoreError::InvalidArgument("managed copy digest mismatch"));
    }
    crate::asr::with_pcm(&path, |samples| {
        let mut pipeline =
            OwnedDiarizationPipeline::from_dir(directory(storage), ExecutionMode::Cpu)
                .map_err(|_| CoreError::InvalidModel)?;
        let result = pipeline.run(samples).map_err(|_| CoreError::NoSpeakers)?;
        let features = result
            .speaker_centroids()
            .into_iter()
            .map(|c| (c.label, c.embedding))
            .collect();
        let mut turns: Vec<_> = result
            .exclusive_segments
            .into_iter()
            .map(|s| (s.start, s.end, s.speaker))
            .collect();
        turns.sort_by(|a, b| a.0.total_cmp(&b.0));
        Ok(Analysis { turns, features })
    })
}

fn similarity(a: &[f32], b: &[f32]) -> f32 {
    if a.is_empty() || a.len() != b.len() {
        return -1.;
    }
    let (mut dot, mut aa, mut bb) = (0., 0., 0.);
    for (&x, &y) in a.iter().zip(b) {
        dot += x * y;
        aa += x * x;
        bb += y * y;
    }
    if aa <= 0. || bb <= 0. {
        -1.
    } else {
        (dot / (aa * bb).sqrt()).clamp(-1., 1.)
    }
}

impl Analysis {
    // A hint caps the number of clusters, never invents additional speakers.
    fn limit(&mut self, count: Option<i32>) -> Result<()> {
        let Some(n) = count else { return Ok(()) };
        if !(1..=32).contains(&n) {
            return Err(CoreError::InvalidArgument("speaker count"));
        }
        if n == 1 {
            for (_, _, id) in &mut self.turns {
                *id = "one".into();
            }
            return Ok(());
        }
        while self.features.len() > n as usize {
            let mut best = None;
            for (i, (a, x)) in self.features.iter().enumerate() {
                for (b, y) in self.features.iter().skip(i + 1) {
                    let score = similarity(x, y);
                    if best.as_ref().is_none_or(|(s, _, _)| score > *s) {
                        best = Some((score, a.clone(), b.clone()));
                    }
                }
            }
            let Some((_, keep, remove)) = best else { break };
            let other = self.features.remove(&remove).unwrap();
            for (v, x) in self.features.get_mut(&keep).unwrap().iter_mut().zip(other) {
                *v = (*v + x) * 0.5;
            }
            for (_, _, label) in &mut self.turns {
                if *label == remove {
                    label.clone_from(&keep);
                }
            }
        }
        Ok(())
    }
}

/// Only for a freshly recognised transcript. Re-analysis of saved edits
/// intentionally leaves all boundaries and phrase IDs unchanged.
pub fn annotate_import(storage: &Storage, record: &Recording) -> Result<Transcript> {
    let mut analysis = detect(storage, record)?;
    analysis.limit(record.speaker_count)?;
    split_words(&record.transcript, &analysis.turns)
}

fn split_words(input: &Transcript, turns: &[Turn]) -> Result<Transcript> {
    let mut out = Transcript {
        names: vec![],
        phrases: vec![],
        extra: input.extra.clone(),
    };
    let mut cursor = 0;
    for phrase in &input.phrases {
        let words: Vec<_> = phrase.text.split_whitespace().collect();
        let Some(starts) = phrase.word_starts.as_ref().filter(|ts| {
            ts.len() == words.len()
                && ts.len() > 1
                && ts.windows(2).all(|a| a[0] <= a[1])
                && ts[0] >= phrase.start
                && ts[ts.len() - 1] < phrase.end
                && phrase.manual_speaker != Some(true)
        }) else {
            out.phrases.push(phrase.clone());
            continue;
        };
        let mut first = 0;
        let mut voice = None;
        let mut begin = phrase.start;
        for (i, &at) in starts.iter().enumerate() {
            while cursor < turns.len() && turns[cursor].1 <= at {
                cursor += 1;
            }
            let Some((start, _, id)) = turns.get(cursor).filter(|(s, _, _)| *s <= (at + 0.08))
            else {
                continue;
            };
            if voice.is_some_and(|last| last != id) && i > first {
                let edge = (*start).min(at).max(starts[i - 1] + 0.001);
                if edge - begin < 0.15 || phrase.end - edge < 0.15 || edge > at {
                    continue;
                }
                let mut part = phrase.clone();
                if first > 0 {
                    part.id = uuid::Uuid::new_v4();
                }
                part.start = begin;
                part.end = edge;
                part.text = words[first..i].join(" ");
                part.word_starts = Some(starts[first..i].to_vec());
                out.phrases.push(part);
                begin = edge;
                first = i;
            }
            voice = Some(id);
        }
        let mut last = phrase.clone();
        if first > 0 {
            last.id = uuid::Uuid::new_v4();
            last.start = begin;
            last.text = words[first..].join(" ");
            last.word_starts = Some(starts[first..].to_vec());
        }
        out.phrases.push(last);
    }
    let plan = assign(&out, turns)?;
    out.names = plan.names;
    for (phrase, speaker) in out.phrases.iter_mut().zip(plan.speakers) {
        phrase.speaker = speaker;
    }
    Ok(out)
}

/// Build one reference only from the selected speech intervals. No audio
/// or features from the other participants are persisted by this operation.
pub fn sample(storage: &Storage, record: &Recording, speaker: i32) -> Result<Vec<f32>> {
    if !verified(storage) {
        return Err(CoreError::SpeakerModelMissing);
    }
    let path = storage.copy(record).ok_or(CoreError::NoSpeakers)?;
    if Storage::checksum(&path)? != record.media.as_ref().unwrap().copy_digest {
        return Err(CoreError::NoSpeakers);
    }
    crate::asr::with_pcm(&path, |pcm| {
        let mut sample = Vec::new();
        for p in record
            .transcript
            .phrases
            .iter()
            .filter(|p| p.speaker == speaker)
        {
            let a = (p.start * 16000.) as usize;
            let b = ((p.end * 16000.) as usize).min(pcm.len());
            if b > a {
                sample.extend_from_slice(&pcm[a..b.min(a + 960000 - sample.len())]);
            }
            if sample.len() == 960000 {
                break;
            }
        }
        if sample.len() < 32000 {
            return Err(CoreError::InvalidArgument(
                "Нужно не менее двух секунд речи.",
            ));
        }
        let mut pipeline =
            OwnedDiarizationPipeline::from_dir(directory(storage), ExecutionMode::Cpu)
                .map_err(|_| CoreError::InvalidModel)?;
        let result = pipeline.run(&sample).map_err(|_| CoreError::NoSpeakers)?;
        let mut centers = result.speaker_centroids();
        if centers.len() != 1 {
            return Err(CoreError::InvalidArgument("Нужен образец с одним голосом."));
        }
        Ok(centers.remove(0).embedding)
    })
}

pub fn compare_sample(a: &[f32], b: &[f32]) -> f32 {
    similarity(a, b)
}

// Keep the speaker with the most speech in the phrase, summing disjoint
// turns. No speech evidence means "Без подписи", never a guessed identity.
fn assign(text: &Transcript, turns: &[(f64, f64, String)]) -> Result<SpeakerPlan> {
    let mut names = Vec::new();
    let mut manual = BTreeMap::new();
    let mut detected = BTreeMap::new();
    let mut speakers = Vec::with_capacity(text.phrases.len());
    let mut first = 0;
    let mut unassigned = None;
    for p in &text.phrases {
        if p.manual_speaker == Some(true) {
            let name = text.label(p.speaker, false, false);
            let id = *manual.entry(p.speaker).or_insert_with(|| {
                names.push(name);
                names.len() as i32 - 1
            });
            speakers.push(id);
            continue;
        }
        while first < turns.len() && turns[first].1 <= p.start {
            first += 1;
        }
        let mut scores = BTreeMap::new();
        for (start, end, voice) in &turns[first..] {
            if *start >= p.end {
                break;
            }
            let overlap = end.min(p.end) - start.max(p.start);
            if overlap > 0.0 {
                *scores.entry(voice).or_insert(0.0_f64) += overlap;
            }
        }
        let id = if let Some((voice, _)) = scores.into_iter().max_by(|a, b| a.1.total_cmp(&b.1)) {
            *detected.entry(voice).or_insert_with(|| {
                names.push(String::new());
                names.len() as i32 - 1
            })
        } else {
            *unassigned.get_or_insert_with(|| {
                names.push(UNASSIGNED.to_owned());
                names.len() as i32 - 1
            })
        };
        speakers.push(id);
    }
    if detected.is_empty() {
        return Err(CoreError::NoSpeakers);
    }
    Ok(SpeakerPlan { names, speakers })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::Phrase;

    #[test]
    fn changing_voice_splits_at_word_without_losing_timestamps() {
        let mut p = Phrase::new(0., 4., 0, "привет всем добрый день");
        p.word_starts = Some(vec![0.1, 0.7, 2.1, 3.2]);
        let id = p.id;
        let text = Transcript {
            phrases: vec![p],
            ..Default::default()
        };
        let parts = split_words(&text, &[(0., 1.6, "a".into()), (2., 4., "b".into())]).unwrap();
        assert_eq!(parts.phrases.len(), 2);
        assert_eq!(parts.phrases[0].id, id);
        assert_eq!(parts.phrases[0].end, parts.phrases[1].start);
        assert_eq!(parts.phrases[1].speaker, 1);
        assert_eq!(parts.phrases[1].text, "добрый день");
        assert_eq!(parts.phrases[1].word_starts, Some(vec![2.1, 3.2]));
    }

    #[test]
    fn count_hint_merges_closest_centroids() {
        let mut a = Analysis {
            turns: vec![
                (0., 1., "a".into()),
                (1., 2., "b".into()),
                (2., 3., "c".into()),
            ],
            features: BTreeMap::from([
                ("a".into(), vec![0., 1.]),
                ("b".into(), vec![1., 0.]),
                ("c".into(), vec![0., 0.99]),
            ]),
        };
        a.limit(Some(2)).unwrap();
        assert_eq!(a.turns[2].2, "a");
        assert_ne!(a.turns[1].2, "a");
        assert!(a.limit(Some(0)).is_err());
    }

    #[test]
    fn preserves_manual_assignments_and_never_fills_silence() {
        let mut text = Transcript::default();
        text.names.push("Анна".into());
        text.phrases = (0..5)
            .map(|i| Phrase::new(i as f64, i as f64 + 1., 0, "a"))
            .collect();
        text.phrases[3].manual_speaker = Some(true);
        let plan = assign(
            &text,
            &[
                (0., 0.3, "a".into()),
                (0.3, 0.7, "b".into()),
                (0.7, 1.0, "a".into()),
                (1., 2., "b".into()),
                (2., 4., "a".into()),
            ],
        )
        .unwrap();
        assert_eq!(plan.speakers, [0, 1, 0, 2, 3]);
        assert_eq!(plan.names, ["", "", "Анна", UNASSIGNED]);
        assert!(assign(&text, &[]).is_err());
    }

    #[test]
    fn cancelled_package_never_replaces_existing_files() {
        let dir = tempfile::tempdir().unwrap();
        let storage = Storage::new(dir.path());
        let old = directory(&storage);
        std::fs::create_dir_all(&old).unwrap();
        std::fs::write(old.join(FILES[0].0), b"previous").unwrap();
        assert!(matches!(
            install(&storage, |_, _| false),
            Err(CoreError::DownloadCancelled)
        ));
        assert_eq!(std::fs::read(old.join(FILES[0].0)).unwrap(), b"previous");
        assert!(!verified(&storage));
        assert_eq!(std::fs::read_dir(storage.models()).unwrap().count(), 1);
    }
}
