use std::collections::VecDeque;
use uuid::Uuid;
use zvuk_core::{Phrase, Recording};

const LIMIT: usize = 64;

// Each direction stores the inverse of an edit. Job state, media, other
// phrases, minutes and chat never become part of the undo stack.
#[derive(Clone)]
pub enum Change {
    Title(String),
    Range {
        index: usize,
        expected: Vec<Uuid>,
        replacement: Vec<Phrase>,
        stale: bool,
    },
    Phrase {
        id: Uuid,
        text: String,
        starts: Option<Vec<f64>>,
        speaker: i32,
        manual: Option<bool>,
        names: Vec<String>,
        stale: bool,
    },
    Voices {
        count: Option<Option<i32>>,
        speakers: Vec<(Uuid, i32)>,
        manual: Option<Vec<Option<bool>>>,
        names: Vec<String>,
        diarize: bool,
        stale: bool,
    },
}

impl Change {
    pub fn range(index: usize, old: &[Phrase], new: &[Phrase]) -> Self {
        Self::Range {
            index,
            expected: old.iter().map(|p| p.id).collect(),
            replacement: new.to_vec(),
            stale: true,
        }
    }
    pub fn phrase(record: &Recording, phrase: &Phrase) -> Self {
        Self::Phrase {
            id: phrase.id,
            text: phrase.text.clone(),
            starts: phrase.word_starts.clone(),
            speaker: phrase.speaker,
            manual: phrase.manual_speaker,
            names: record.transcript.names.clone(),
            stale: record.minutes_stale,
        }
    }
    pub fn apply(self, record: &mut Recording) -> Option<Self> {
        match self {
            Self::Title(title) => Some(Self::Title(std::mem::replace(&mut record.title, title))),
            Self::Range {
                index,
                expected,
                replacement,
                stale,
            } => {
                let end = index.checked_add(expected.len())?;
                let phrases = &mut record.transcript.phrases;
                if !phrases.get(index..end)?.iter().map(|p| p.id).eq(expected) {
                    return None;
                }
                let expected = replacement.iter().map(|p| p.id).collect();
                let replacement = phrases.splice(index..end, replacement).collect();
                Some(Self::Range {
                    index,
                    expected,
                    replacement,
                    stale: std::mem::replace(&mut record.minutes_stale, stale),
                })
            }
            Self::Phrase {
                id,
                text,
                starts,
                speaker,
                manual,
                names,
                stale,
            } => {
                let i = record.transcript.phrases.iter().position(|p| p.id == id)?;
                let previous = Self::phrase(record, &record.transcript.phrases[i]);
                let p = &mut record.transcript.phrases[i];
                p.text = text;
                p.word_starts = starts;
                p.speaker = speaker;
                p.manual_speaker = manual;
                record.transcript.names = names;
                record.minutes_stale = stale;
                Some(previous)
            }
            Self::Voices {
                count,
                speakers,
                manual,
                names,
                diarize,
                stale,
            } => {
                let transcript = &mut record.transcript;
                if !transcript
                    .phrases
                    .iter()
                    .map(|p| p.id)
                    .eq(speakers.iter().map(|(id, _)| *id))
                {
                    return None;
                }
                let previous = Self::Voices {
                    count: count.map(|n| std::mem::replace(&mut record.speaker_count, n)),
                    manual: manual.as_ref().map(|_| {
                        transcript
                            .phrases
                            .iter()
                            .map(|p| p.manual_speaker)
                            .collect()
                    }),
                    speakers: transcript
                        .phrases
                        .iter()
                        .map(|p| (p.id, p.speaker))
                        .collect(),
                    names: std::mem::replace(&mut transcript.names, names),
                    diarize: std::mem::replace(&mut record.diarize, diarize),
                    stale: std::mem::replace(&mut record.minutes_stale, stale),
                };
                for (i, (p, (_, speaker))) in
                    transcript.phrases.iter_mut().zip(speakers).enumerate()
                {
                    p.speaker = speaker;
                    if let Some(flags) = &manual {
                        p.manual_speaker = flags[i];
                    }
                }
                Some(previous)
            }
        }
    }
}

#[derive(Clone, Copy)]
pub enum Action {
    Edit,
    Undo,
    Redo,
}

#[derive(Default)]
pub struct History {
    undo: VecDeque<Change>,
    redo: VecDeque<Change>,
}

impl History {
    pub fn pending(&self, action: Action) -> Option<Change> {
        match action {
            Action::Undo => self.undo.back(),
            Action::Redo => self.redo.back(),
            Action::Edit => None,
        }
        .cloned()
    }
    pub fn committed(&mut self, action: Action, inverse: Change) {
        let destination = match action {
            Action::Edit => {
                self.redo.clear();
                &mut self.undo
            }
            Action::Undo => {
                self.undo.pop_back();
                &mut self.redo
            }
            Action::Redo => {
                self.redo.pop_back();
                &mut self.undo
            }
        };
        if destination.len() == LIMIT {
            destination.pop_front();
        }
        destination.push_back(inverse);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use zvuk_core::Stage;
    #[test]
    fn range_history_preserves_ids_manual_choices_words_and_other_edits() {
        let mut r = Recording::new("fixture.mp3".into());
        let mut first = Phrase::new(0., 2., 0, "one two");
        first.manual_speaker = Some(true);
        first.word_starts = Some(vec![0.1, 1.]);
        r.transcript.phrases = vec![first, Phrase::new(2., 4., 1, "tail")];
        let before = r.transcript.clone();
        let mut after = before.clone();
        after.split(1.).unwrap();
        let split = Change::range(0, &before.phrases[..1], &after.phrases[..2]);
        let restore = split.apply(&mut r).unwrap();
        assert_eq!(r.transcript, after);
        r.title = "renamed".into();
        let repeat = restore.clone().apply(&mut r).unwrap();
        assert_eq!(r.transcript, before);
        assert_eq!(r.title, "renamed");
        assert!(restore.apply(&mut r).is_none());
        repeat.apply(&mut r).unwrap();
        assert_eq!(r.transcript, after);
        let mut merged = after.clone();
        assert!(merged.merge(0..2));
        let join = Change::range(0, &after.phrases[..2], &merged.phrases[..1]);
        let rollback = join.apply(&mut r).unwrap();
        assert_eq!(r.transcript, merged);
        rollback.apply(&mut r).unwrap();
        assert_eq!(r.transcript, after);
    }
    #[test]
    fn voice_undo_preserves_manual_choices_and_timings() {
        let mut record = Recording::new("demo.mp3".into());
        let mut p = Phrase::new(0., 1., 0, "text");
        p.word_starts = Some(vec![0.2]);
        p.manual_speaker = Some(true);
        record.transcript.phrases.push(p.clone());
        let before = record.transcript.clone();
        let edit = Change::Voices {
            count: None,
            manual: None,
            speakers: vec![(p.id, 1)],
            names: vec!["A".into(), "B".into()],
            diarize: true,
            stale: true,
        };
        let inverse = edit.clone().apply(&mut record).unwrap();
        assert!(record.diarize && record.minutes_stale);
        assert_eq!(record.transcript.phrases[0].speaker, 1);
        inverse.apply(&mut record).unwrap();
        assert_eq!(record.transcript, before);
        record.transcript.phrases[0].id = Uuid::new_v4();
        assert!(edit.apply(&mut record).is_none());
    }
    #[test]
    fn undoing_a_title_does_not_revert_recognition() {
        let mut r = Recording::new("test.mp3".into());
        r.status = Stage::Queued;
        let mut h = History::default();
        h.committed(
            Action::Edit,
            Change::Title("new".into()).apply(&mut r).unwrap(),
        );
        r.status = Stage::Ready;
        r.transcript.phrases.push(Phrase::new(0., 1., 0, "text"));
        let inverse = h.pending(Action::Undo).unwrap().apply(&mut r).unwrap();
        assert_eq!(
            (r.title.as_str(), r.status, r.transcript.phrases.len()),
            ("test", Stage::Ready, 1)
        );
        assert!(h.pending(Action::Undo).is_some()); // failed save does not consume history
        assert!(h.pending(Action::Redo).is_none());
        h.committed(Action::Undo, inverse);
        h.pending(Action::Redo).unwrap().apply(&mut r).unwrap();
        assert_eq!(r.title, "new");
        for _ in 0..100 {
            h.committed(Action::Edit, Change::Title("x".into()));
        }
        assert_eq!(h.undo.len(), LIMIT);
        assert!(h.redo.is_empty());
    }
}
