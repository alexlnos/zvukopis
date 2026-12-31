//! Pointer coordinates are relative to the full, possibly zoomed, drawing area.
//! The drag holds only indices and times. One edit is committed on release.
use std::ops::Range;
use zvuk_core::Transcript;

#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct Span {
    pub anchor: usize,
    pub head: usize,
}

impl Span {
    pub fn range(self) -> Range<usize> {
        self.anchor.min(self.head)..self.anchor.max(self.head) + 1
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) enum Preview {
    Seek {
        time: f64,
        index: Option<usize>,
    },
    Select(Span),
    Move {
        index: usize,
        start: bool,
        time: f64,
    },
}

#[derive(Clone, Copy)]
pub(super) struct Drag {
    x: f64,
    px: f64,
    duration: f64,
    extend: bool,
    anchor: Option<usize>,
    edge: Option<(usize, bool)>,
    pub dx: f64,
}

// Only the active phrase has handles. Shared boundaries are therefore
// unambiguous and a click on a neighbouring phrase never edits it.
pub(super) fn handle(
    t: &Transcript,
    current: Option<usize>,
    px: f64,
    x: f64,
) -> Option<(usize, bool)> {
    let i = current?;
    let p = t.phrases.get(i)?;
    let left = (p.start * px - x).abs();
    let right = (p.end * px - x).abs();
    (left.min(right) <= 8.).then_some((i, left <= right))
}

impl Drag {
    pub fn edge(self) -> Option<(usize, bool)> {
        self.edge
    }

    pub fn on_edge(self) -> bool {
        self.edge.is_some()
    }

    pub fn new(
        t: &Transcript,
        current: Option<usize>,
        x: f64,
        width: i32,
        duration: f64,
        shift: bool,
    ) -> Option<Self> {
        if width <= 0 || !duration.is_finite() || duration <= 0. || !x.is_finite() {
            return None;
        }
        let px = f64::from(width) / duration;
        let hit = t.index_at(x / px);
        let extend = shift && current.is_some();
        let anchor = if extend { current } else { hit };
        let edge = if extend {
            None
        } else {
            handle(t, current, px, x)
        };
        Some(Self {
            x,
            px,
            duration,
            extend,
            anchor,
            edge,
            dx: 0.,
        })
    }

    pub fn preview(&self, t: &Transcript) -> Preview {
        let at = ((self.x + self.dx) / self.px).clamp(0., self.duration);
        let moved = self.dx.abs() >= 3.;
        if moved
            && let Some((index, start)) = self.edge
            && let Some(p) = t.phrases.get(index)
        {
            let prev = index.checked_sub(1).map_or(0., |i| t.phrases[i].end);
            let next = t.phrases.get(index + 1).map_or(self.duration, |p| p.start);
            // Offset from the original edge so grabbing either side of a grip
            // doesn't make the timestamp jump. Enforce the core's 120 ms limit.
            let (original, min, max) = if start {
                (p.start, prev, p.end - 0.12)
            } else {
                (p.end, p.start + 0.12, next.min(self.duration))
            };
            let time = if min <= max {
                (((original + self.dx / self.px) * 1000.).round() / 1000.).clamp(min, max)
            } else {
                original
            };
            return Preview::Move { index, start, time };
        }
        if (moved || self.extend)
            && let Some(anchor) = self.anchor
            && anchor < t.phrases.len()
        {
            // Keep the last touched phrase when the pointer is in a silent gap.
            let head = if at < t.phrases[anchor].start {
                t.phrases.partition_point(|p| p.end <= at).min(anchor)
            } else {
                t.phrases
                    .partition_point(|p| p.start <= at)
                    .saturating_sub(1)
                    .max(anchor)
            };
            if anchor != head {
                return Preview::Select(Span { anchor, head });
            }
        }
        Preview::Seek {
            time: at,
            index: t.index_at(at),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use zvuk_core::Phrase;
    fn fixture() -> Transcript {
        Transcript {
            phrases: (0..4)
                .map(|i| {
                    let at = f64::from(i * 2);
                    Phrase::new(at, at + 1.5, i % 2, "phrase")
                })
                .collect(),
            ..Default::default()
        }
    }
    #[test]
    fn dragging_handles_is_relative_and_retime_stays_inside_neighbours() {
        let mut t = fixture();
        for (x, dx, start, expected) in [
            (204., 20., true, 2.2),
            (202., -250., true, 1.5),
            (350., 230., false, 4.),
            (349., -200., false, 2.12),
        ] {
            let mut drag = Drag::new(&t, Some(1), x, 800, 8., false).unwrap();
            drag.dx = dx;
            let before = t.clone();
            let Preview::Move {
                index,
                start: side,
                time,
            } = drag.preview(&t)
            else {
                panic!()
            };
            assert_eq!((index, side), (1, start));
            assert!((time - expected).abs() < 1e-8);
            let (a, b) = if start { (time, 3.5) } else { (2., time) };
            t.retime(index, a, b, 8.).unwrap();
            assert_eq!(t.phrases[0], before.phrases[0]);
            assert_eq!(t.phrases[2], before.phrases[2]);
            t = before;
        }
    }
    #[test]
    fn drag_in_both_directions_and_shift_click_form_contiguous_ranges() {
        let t = fixture();
        for (x, dx, shift, expected) in [
            (35., 620., false, 0..4),
            (675., -520., false, 1..4),
            (205., 0., true, 1..4),
            (75., 0., true, 0..4),
        ] {
            let mut drag = Drag::new(&t, Some(3), x, 800, 8., shift).unwrap();
            drag.dx = dx;
            let Preview::Select(span) = drag.preview(&t) else {
                panic!()
            };
            assert_eq!(span.range(), expected);
        }
    }
    #[test]
    fn tiny_motion_and_empty_tracks_only_seek() {
        let t = fixture();
        let mut drag = Drag::new(&t, Some(1), 800., 3200, 8., false).unwrap();
        drag.dx = 2.;
        assert!(matches!(
            drag.preview(&t),
            Preview::Seek { index: Some(1), .. }
        ));
        assert!(Drag::new(&t, None, 0., 0, 0., false).is_none());
        assert!(matches!(
            drag.preview(&Transcript::default()),
            Preview::Seek { index: None, .. }
        ));
    }
}
