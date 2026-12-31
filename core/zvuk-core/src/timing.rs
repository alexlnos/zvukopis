use crate::{Phrase, Transcript};
use std::ops::Range;

pub const RATE: usize = 16_000;
const LIMIT: usize = 24 * RATE;
const PADDING: usize = RATE / 5;
const MERGE_GAP: usize = 7 * RATE / 10;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Token {
    pub text: String,
    pub start_ms: usize,
    pub end_ms: usize,
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Word {
    pub text: String,
    pub start: usize,
    pub end: usize,
}
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Turn {
    pub start: usize,
    pub end: usize,
    pub person: String,
}

/// Deterministic splitting used before inference. No sample is discarded;
/// continuous speech is cut in the quietest local 100 ms window.
pub fn windows(speech: &[Range<usize>], count: usize, wave: &[u8]) -> Vec<Range<usize>> {
    if count == 0 || speech.is_empty() {
        return vec![];
    }
    let mut result = Vec::new();
    let mut i = 0;
    while i < speech.len() {
        let first = i;
        let mut start = speech[i].start.saturating_sub(PADDING);
        while i + 1 < speech.len() && speech[i + 1].start.saturating_sub(speech[i].end) <= MERGE_GAP
        {
            i += 1;
        }
        let end = (speech[i].end + PADDING).min(count);
        let mut next = first;
        while end - start > LIMIT {
            let upper = (start + LIMIT).min(end.saturating_sub(2 * RATE));
            let lower = (start + 2 * RATE).max(upper.saturating_sub(8 * RATE));
            let mut best_gap = 0;
            let mut cut = upper;
            while next < i {
                let (left, right) = (speech[next].end, speech[next + 1].start);
                let mid = (left + right) / 2;
                if mid > upper {
                    break;
                }
                if mid >= lower && right - left >= best_gap {
                    best_gap = right - left;
                    cut = mid;
                }
                next += 1;
            }
            if best_gap == 0 {
                let mut best = usize::MAX;
                let begin = lower.div_ceil(320);
                let finish = wave.len().saturating_sub(3).min(upper / 320);
                if begin <= finish {
                    for frame in begin..=finish {
                        let energy = (frame - 2..=frame + 2)
                            .map(|j| wave.get(j).copied().unwrap_or(0) as usize)
                            .sum::<usize>();
                        if energy <= best {
                            best = energy;
                            cut = frame * 320;
                        }
                    }
                }
            }
            result.push(start..cut);
            start = cut;
        }
        if end > start {
            result.push(start..end);
        }
        i += 1;
    }
    result
}

pub fn words(tokens: &[Token], text: &str, window: &Range<usize>) -> Vec<Word> {
    let mut words = Vec::new();
    let mut pending: Option<Word> = None;
    for token in tokens {
        let piece = token.text.as_str();
        if piece.is_empty() {
            continue;
        }
        let starts = piece.starts_with('▁') || piece.starts_with(' ');
        if starts
            && let Some(word) = pending.take()
            && !word.text.is_empty()
        {
            words.push(word);
        }
        let part = if starts {
            piece.chars().skip(1).collect::<String>()
        } else {
            piece.to_owned()
        };
        let a = window.start + token.start_ms * 16;
        let b = window.end.min(window.start + token.end_ms * 16);
        if a < window.start || b < a {
            return vec![];
        }
        let word = pending.get_or_insert_with(|| Word {
            text: String::new(),
            start: a,
            end: b,
        });
        word.text.push_str(&part);
        word.end = b;
    }
    if let Some(word) = pending
        && !word.text.is_empty()
    {
        words.push(word);
    }
    let formatted = text.split_whitespace().collect::<Vec<_>>();
    if words.len() != formatted.len() {
        return vec![];
    }
    for i in 0..words.len() {
        if i > 0 && words[i].start < words[i - 1].start {
            return vec![];
        }
        words[i].text = formatted[i].into();
    }
    words
}

pub fn person<'a>(range: &Range<usize>, turns: &'a [Turn]) -> Option<&'a str> {
    let mut best = 0;
    let mut who = None;
    for turn in turns {
        let overlap = range
            .end
            .min(turn.end)
            .saturating_sub(range.start.max(turn.start));
        if overlap > best {
            best = overlap;
            who = Some(turn.person.as_str());
        }
    }
    who
}
fn speaker_index(person: Option<&str>, people: &mut Vec<String>) -> i32 {
    let Some(person) = person else {
        return -1;
    };
    if let Some(i) = people.iter().position(|p| p == person) {
        return i as i32;
    }
    people.push(person.into());
    people.len() as i32 - 1
}

pub fn phrases(
    words: &[Word],
    window: &Range<usize>,
    turns: &[Turn],
    diarize: bool,
    people: &mut Vec<String>,
) -> Vec<Phrase> {
    if words.is_empty() {
        return vec![];
    }
    let mut groups: Vec<(usize, Option<String>)> = Vec::new();
    let mut assignments = Vec::new();
    for (i, word) in words.iter().enumerate() {
        let next = words.get(i + 1).map_or(window.end, |w| w.start);
        let start = window.start.max(word.start.saturating_sub(1600));
        let end = window.end.min(word.end.max(next.min(word.start + 4000)));
        assignments.push(if diarize {
            person(&(start..start.max(end)), turns).map(str::to_owned)
        } else {
            None
        });
    }
    for i in 0..words.len() {
        let close_before = i > 0 && words[i].start.saturating_sub(words[i - 1].end) <= RATE / 3;
        let close_after =
            i + 1 < words.len() && words[i + 1].start.saturating_sub(words[i].end) <= RATE / 3;
        let assigned = assignments[i]
            .clone()
            .or_else(|| close_before.then(|| assignments[i - 1].clone()).flatten())
            .or_else(|| close_after.then(|| assignments[i + 1].clone()).flatten());
        let Some((_, current)) = groups.last() else {
            groups.push((i, assigned));
            continue;
        };
        let previous = &words[i - 1];
        let elapsed = words[i]
            .start
            .saturating_sub(words[groups.last().unwrap().0].start);
        let change = assigned.is_some() && *current != assigned;
        let pause = words[i].start.saturating_sub(previous.end);
        let punctuation = previous
            .text
            .chars()
            .last()
            .is_some_and(|c| ".?!…".contains(c));
        let split = change
            || pause > RATE * 8 / 10
            || (punctuation && elapsed >= RATE * 2)
            || elapsed >= RATE * 9
            || (elapsed >= RATE * 5 && pause > RATE / 3);
        if split && elapsed >= RATE / 8 && words[i].start > previous.start {
            groups.push((i, assigned));
        }
    }
    let mut result = Vec::new();
    for i in 0..groups.len() {
        let first = groups[i].0;
        let next = groups.get(i + 1).map_or(words.len(), |g| g.0);
        let slice = &words[first..next];
        let left = if first == 0 {
            window.start
        } else {
            seam(&words[first - 1], &words[first])
        };
        let right = if next == words.len() {
            window.end
        } else {
            seam(&words[next - 1], &words[next])
        };
        let start = left.max(words[first].start.saturating_sub(3200));
        let end = right.min(words[next - 1].end + 3840);
        if end <= start {
            return vec![];
        }
        let mut p = Phrase::new(
            start as f64 / RATE as f64,
            end as f64 / RATE as f64,
            if diarize {
                speaker_index(groups[i].1.as_deref(), people)
            } else {
                0
            },
            slice
                .iter()
                .map(|w| w.text.as_str())
                .collect::<Vec<_>>()
                .join(" "),
        );
        p.word_starts = Some(slice.iter().map(|w| w.start as f64 / RATE as f64).collect());
        result.push(p);
    }
    result
}
fn seam(left: &Word, right: &Word) -> usize {
    let center = (left.end + right.start) / 2;
    right
        .start
        .min((left.start + 1).max(center.min(right.start.saturating_sub(1280))))
}

pub fn finish_transcript(phrases: &mut [Phrase], people: &[String], turns: &[Turn]) -> Transcript {
    let mut ids = people.to_vec();
    let mut unmatched = Vec::new();
    let mut cursor = 0;
    let margin = RATE * 15 / 100;
    for (i, p) in phrases.iter_mut().enumerate() {
        if p.speaker >= 0 {
            continue;
        }
        let start = ((p.start * RATE as f64).round() as usize).saturating_sub(margin);
        let end = (p.end * RATE as f64).round() as usize + margin;
        while cursor < turns.len() && turns[cursor].end <= start {
            cursor += 1;
        }
        let nearby = turns[cursor..]
            .iter()
            .take_while(|t| t.start < end)
            .filter(|t| t.end > start)
            .collect::<Vec<_>>();
        if let Some(first) = nearby.first()
            && nearby.iter().all(|t| t.person == first.person)
        {
            p.speaker = speaker_index(Some(&first.person), &mut ids);
            continue;
        }
        unmatched.push(i);
    }
    let mut names = (0..ids.len())
        .map(|i| format!("Спикер {}", i + 1))
        .collect::<Vec<_>>();
    if !unmatched.is_empty() {
        for i in unmatched {
            phrases[i].speaker = names.len() as i32;
        }
        names.push(crate::UNASSIGNED.into());
    }
    Transcript {
        phrases: phrases.to_vec(),
        names,
        ..Default::default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn packing_matches_macos() {
        let s = [500..16000, 21000..32000, 55000..63200];
        assert_eq!(windows(&s, 64000, &[]), [0..35200, 51800..64000]);
        let long = [0..300000, 308000..360000, 362000..450000];
        assert_eq!(windows(&long, 450000, &[]), [0..304000, 304000..450000]);
    }
    #[test]
    fn continuous_speech_is_lossless() {
        for count in [LIMIT, LIMIT + 1, LIMIT * 2 - 1, LIMIT * 4 + 900] {
            let r = windows(
                std::slice::from_ref(&(0..count)),
                count,
                &vec![40; count / 320],
            );
            assert_eq!(r.iter().map(|w| w.len()).sum::<usize>(), count);
            assert!(r.iter().all(|w| w.len() <= LIMIT && w.len() >= 2 * RATE));
        }
    }
    #[test]
    fn alignment_preserves_formatting() {
        let tokens = [
            Token {
                text: "▁Нач".into(),
                start_ms: 200,
                end_ms: 240,
            },
            Token {
                text: "нём".into(),
                start_ms: 560,
                end_ms: 600,
            },
            Token {
                text: "▁в".into(),
                start_ms: 680,
                end_ms: 720,
            },
            Token {
                text: "▁".into(),
                start_ms: 800,
                end_ms: 840,
            },
            Token {
                text: "6".into(),
                start_ms: 850,
                end_ms: 890,
            },
            Token {
                text: ".".into(),
                start_ms: 980,
                end_ms: 1020,
            },
            Token {
                text: "▁OK".into(),
                start_ms: 1600,
                end_ms: 1640,
            },
            Token {
                text: "!".into(),
                start_ms: 1800,
                end_ms: 1840,
            },
        ];
        let w = words(&tokens, "Начнём в 6. OK!", &(RATE..RATE * 3));
        assert_eq!(
            w.iter().map(|w| w.text.as_str()).collect::<Vec<_>>(),
            ["Начнём", "в", "6.", "OK!"]
        );
    }
    #[test]
    fn no_guess_between_speakers() {
        let turns = [
            Turn {
                start: RATE,
                end: RATE * 2,
                person: "A".into(),
            },
            Turn {
                start: RATE * 3,
                end: RATE * 4,
                person: "B".into(),
            },
            Turn {
                start: RATE * 4 + 4000,
                end: RATE * 5,
                person: "A".into(),
            },
        ];
        let mut p = [
            Phrase::new(0.1, 0.2, -1, "Эй."),
            Phrase::new(0.6, 0.95, -1, "Да?"),
            Phrase::new(2.02, 2.22, -1, "Ага."),
            Phrase::new(3.2, 3.9, 1, "Нет."),
            Phrase::new(4.03, 4.21, -1, "Да."),
        ];
        let t = finish_transcript(&mut p, &["A".into(), "B".into()], &turns);
        assert_eq!(t.names, ["Спикер 1", "Спикер 2", "Без подписи"]);
        assert_eq!(
            t.phrases.iter().map(|p| p.speaker).collect::<Vec<_>>(),
            [2, 0, 0, 1, 2]
        );
    }
}
