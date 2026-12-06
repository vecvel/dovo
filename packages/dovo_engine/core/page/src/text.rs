//! The text-only sink: every glyph's Unicode with its place on the page, nothing else. With it an
//! interpreter builds no paths and opens no images, so reading a document's text is several times
//! faster than reading its pages whole.

use std::ops::Range;

use crate::model::{How, Matrix, Problem, SourceStream};
use crate::sink::{GroupEdge, Sink, TextRunRef, Wants};

/// One glyph in page space (the page's default user space).
#[derive(Clone, Debug, PartialEq)]
pub struct TextGlyph {
    /// The glyph's origin.
    pub x: f32,
    pub y: f32,
    /// Where its advance ends.
    pub end_x: f32,
    pub end_y: f32,
    /// The height of an em in page space.
    pub size: f32,
    /// The font, an opaque id.
    pub font: u32,
    pub how: How,
    /// [`PageText::text`].
    pub text: Range<u32>,
}

/// A page's text as glyphs in paint order. Reading order, words and lines are the layout's.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct PageText {
    pub glyphs: Vec<TextGlyph>,
    pub text: String,
    pub problems: Vec<Problem>,
}

impl PageText {
    pub fn glyph_text(&self, g: &TextGlyph) -> &str {
        &self.text[g.text.start as usize..g.text.end as usize]
    }
}

/// Collects a page's text.
#[derive(Default)]
pub struct TextSink {
    out: PageText,
    /// The placed lists being read: each one's space to the page.
    placed: Vec<Matrix>,
    /// The page's visible area (x0, y0, x1, y1), when glyphs outside it are left out.
    area: Option<[f32; 4]>,
}

impl TextSink {
    pub fn new() -> TextSink {
        TextSink::default()
    }

    /// A sink that leaves out glyphs wholly outside `area` (x0, y0, x1, y1 in page space): what a reader sees, without printer's marks and slugs beyond the trimmed page.
    pub fn visible_in(area: [f32; 4]) -> TextSink {
        TextSink { area: Some(area), ..TextSink::default() }
    }

    pub fn finish(self) -> PageText {
        self.out
    }

    fn to_page(&self) -> Matrix {
        self.placed.last().copied().unwrap_or(Matrix::IDENTITY)
    }
}

impl Sink for TextSink {
    fn wants(&self) -> Wants {
        Wants::TEXT
    }

    fn stream(&mut self, _: SourceStream) -> u32 {
        0
    }

    fn text(&mut self, run: &TextRunRef<'_>) {
        let m = run.matrix.then(&self.to_page());
        let size = (run.size as f64 * m.d.hypot(m.c)) as f32;
        for g in run.glyphs {
            let (x, y, a) = (g.x as f64, g.y as f64 + run.rise as f64, g.advance as f64);
            let origin = m.apply(dovo_draw::Point::new(x, y));
            let end = m.apply(if run.vertical { dovo_draw::Point::new(x, y + a) } else { dovo_draw::Point::new(x + a, y) });
            if let Some([x0, y0, x1, y1]) = self.area {
                // The glyph's box: along its advance, and across it from a fifth of an em below the
                // baseline to four fifths above (half an em either side when vertical). A glyph
                // partly on the area counts, as the reader sees part of it.
                let s = run.size as f64;
                let (lo, hi) = if run.vertical {
                    (m.apply_vector(dovo_draw::Point::new(-s / 2.0, 0.0)), m.apply_vector(dovo_draw::Point::new(s / 2.0, 0.0)))
                } else {
                    (m.apply_vector(dovo_draw::Point::new(0.0, -s / 5.0)), m.apply_vector(dovo_draw::Point::new(0.0, s * 0.8)))
                };
                let xs = [origin.x + lo.x, origin.x + hi.x, end.x + lo.x, end.x + hi.x];
                let ys = [origin.y + lo.y, origin.y + hi.y, end.y + lo.y, end.y + hi.y];
                let (bx0, bx1) = (xs.iter().copied().fold(f64::MAX, f64::min), xs.iter().copied().fold(f64::MIN, f64::max));
                let (by0, by1) = (ys.iter().copied().fold(f64::MAX, f64::min), ys.iter().copied().fold(f64::MIN, f64::max));
                if !(bx1 > x0 as f64 && bx0 < x1 as f64 && by1 > y0 as f64 && by0 < y1 as f64) {
                    continue;
                }
            }
            let start = self.out.text.len() as u32;
            self.out.text.push_str(g.text);
            self.out.glyphs.push(TextGlyph {
                x: origin.x as f32,
                y: origin.y as f32,
                end_x: end.x as f32,
                end_y: end.y as f32,
                size,
                font: run.font,
                how: g.how,
                text: start..self.out.text.len() as u32,
            });
        }
    }

    fn group(&mut self, edge: GroupEdge<'_>) {
        match edge {
            GroupEdge::Begin(place) => {
                let m = place.matrix.then(&place.state.ctm).then(&self.to_page());
                self.placed.push(m);
            }
            GroupEdge::End => {
                self.placed.pop();
            }
        }
    }

    fn problem(&mut self, problem: Problem) {
        self.out.problems.push(problem);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::builder::tests::{glyph, run, state};
    use crate::model::{PlacedKind, ProblemKind, RenderMode, Source};
    use crate::sink::PlaceRef;

    #[test]
    fn glyphs_land_in_page_space() {
        let mut t = TextSink::new();
        assert_eq!(t.wants(), Wants::TEXT);
        let s = state(1, Matrix::IDENTITY);
        let glyphs = [glyph("a", 0.0), glyph("b", 7.2)];
        t.text(&run(&s, &glyphs, RenderMode::Fill));
        // Inside a form placed 100 units up.
        let up = state(2, Matrix::translate(0.0, 100.0));
        let place = PlaceRef {
            state: &up,
            kind: PlacedKind::Form,
            key: 1,
            object: 1,
            matrix: Matrix::scale(2.0, 2.0),
            bbox: None,
            group: None,
            source: Source::default(),
        };
        assert!(!t.reuse(&place));
        t.group(GroupEdge::Begin(&place));
        t.text(&run(&s, &glyphs[..1], RenderMode::Fill));
        t.group(GroupEdge::End);
        t.problem(Problem { kind: ProblemKind::Resource, detail: "font", source: Source::default() });
        let out = t.finish();
        assert_eq!(out.glyphs.len(), 3);
        // Only what lies on the visible area.
        let mut v = TextSink::visible_in([0.0, 0.0, 15.0, 100.0]);
        v.text(&run(&s, &glyphs, RenderMode::Fill));
        assert_eq!(v.finish().text, "a");
        let g = &out.glyphs[1];
        assert_eq!((g.x, g.y, g.size, out.glyph_text(g)), (10.0 + 7.2, 20.0, 12.0, "b"));
        assert!((g.end_x - (10.0 + 7.2 + 0.5)).abs() < 1e-4);
        // The run's matrix (10, 20), then the form's scale 2, then 100 up.
        let f = &out.glyphs[2];
        assert_eq!((f.x, f.y, f.size), (20.0, 140.0, 24.0));
        assert_eq!(out.problems.len(), 1);
    }
}
