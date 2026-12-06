//! The sink that stores a page into its model.

use std::collections::HashMap;
use std::ops::Range;

use crate::model::{
    ImageData, ImageRec, Item, ItemKind, ListId, Mark, Page, Paint, PathRec, Placed, Problem, ShadingRec, Source, SourceStream, State,
    TextRun,
};
use crate::sink::{
    ClipChange, GroupEdge, ImageDataRef, ImageRef, MarkedEdge, PaintRef, PathRef, PlaceRef, ShadingRef, Sink, StateRef, TextRunRef, Wants,
};

/// A list being filled.
struct Open {
    items: Vec<Item>,
    sources: Vec<Source>,
    /// Marks begun in this list and not yet ended (indexes into the page's marks).
    open_marks: Vec<u32>,
    /// Every mark begun in this list (their list id is known when it ends).
    marks: Vec<u32>,
    /// Runs shown in a clipping render mode, waiting for the text object's end.
    clip_runs: Vec<u32>,
    /// The place this list is the content of (none for the page's own list).
    place: Option<Placed>,
    key: u64,
    place_state: u32,
    place_source: Source,
}

impl Open {
    fn new() -> Open {
        Open {
            items: Vec::new(),
            sources: Vec::new(),
            open_marks: Vec::new(),
            marks: Vec::new(),
            clip_runs: Vec::new(),
            place: None,
            key: 0,
            place_state: 0,
            place_source: Source::default(),
        }
    }
}

/// Builds a [`Page`] from what an interpreter reads.
pub struct ModelBuilder {
    page: Page,
    wants: Wants,
    open: Vec<Open>,
    /// The version of the state last stored, and its id.
    last: Option<(u64, u32)>,
    /// Lists already read, by the interpreter's key.
    lists_by_key: HashMap<u64, ListId>,
}

impl ModelBuilder {
    /// A builder that keeps what `wants` names.
    pub fn new(wants: Wants) -> ModelBuilder {
        ModelBuilder { page: Page::default(), wants, open: vec![Open::new()], last: None, lists_by_key: HashMap::new() }
    }

    /// The finished page: lists and marks still open are closed.
    pub fn finish(mut self) -> Page {
        while self.open.len() > 1 {
            self.end_list();
        }
        let main = self.close_list();
        self.page.main = main;
        self.page
    }

    fn values(&mut self, v: &[f32]) -> Range<u32> {
        let start = self.page.values.len() as u32;
        self.page.values.extend_from_slice(v);
        start..self.page.values.len() as u32
    }

    fn paint(&mut self, p: &PaintRef<'_>) -> Paint {
        Paint { space: p.space, components: self.values(p.components), pattern: p.pattern }
    }

    /// The id of `s`, stored when it differs from the last one.
    fn state(&mut self, s: &StateRef<'_>) -> u32 {
        if let Some((v, id)) = self.last
            && v == s.version
        {
            return id;
        }
        let state = State {
            ctm: s.ctm,
            fill: self.paint(&s.fill),
            stroke: self.paint(&s.stroke),
            line_width: s.line_width,
            cap: s.cap,
            join: s.join,
            miter_limit: s.miter_limit,
            dash: self.values(s.dash),
            dash_phase: s.dash_phase,
            blend: s.blend,
            fill_alpha: s.fill_alpha,
            stroke_alpha: s.stroke_alpha,
            soft_mask: s.soft_mask,
            intent: s.intent,
            fill_overprint: s.fill_overprint,
            stroke_overprint: s.stroke_overprint,
            flatness: s.flatness,
        };
        let id = self.page.states.len() as u32;
        self.page.states.push(state);
        self.last = Some((s.version, id));
        id
    }

    fn push(&mut self, kind: ItemKind, index: u32, state: u32, source: Source) {
        let keep_source = self.wants.has(Wants::SOURCE);
        let open = self.open.last_mut().expect("the page's list is always open");
        open.items.push(Item { kind, index, state });
        if keep_source {
            open.sources.push(source);
        }
    }

    fn path_rec(&mut self, verbs: &[crate::model::Verb], points: &[f32]) -> (Range<u32>, Range<u32>) {
        let v = self.page.verbs.len() as u32;
        self.page.verbs.extend_from_slice(verbs);
        let p = self.page.points.len() as u32;
        self.page.points.extend_from_slice(points);
        (v..self.page.verbs.len() as u32, p..self.page.points.len() as u32)
    }

    /// Moves the innermost list into the page; returns its id.
    fn close_list(&mut self) -> ListId {
        let mut open = self.open.pop().expect("a list to close");
        let id = self.page.lists.len() as ListId;
        let start = self.page.items.len() as u32;
        for &m in &open.marks {
            let mark = &mut self.page.marks[m as usize];
            mark.list = id;
        }
        for m in open.open_marks.drain(..) {
            self.page.marks[m as usize].items.end = open.items.len() as u32;
        }
        self.page.items.append(&mut open.items);
        self.page.item_sources.append(&mut open.sources);
        self.page.lists.push(start..self.page.items.len() as u32);
        if let Some(mut place) = open.place.take() {
            place.list = id;
            self.lists_by_key.insert(open.key, id);
            let index = self.page.placed.len() as u32;
            self.page.placed.push(place);
            self.push(ItemKind::Place, index, open.place_state, open.place_source);
        }
        id
    }

    fn end_list(&mut self) {
        if self.open.len() > 1 {
            self.close_list();
        }
    }

    fn placed(p: &PlaceRef<'_>, list: ListId) -> Placed {
        Placed { kind: p.kind, list, matrix: p.matrix, bbox: p.bbox, group: p.group, object: p.object }
    }
}

impl Sink for ModelBuilder {
    fn wants(&self) -> Wants {
        self.wants
    }

    fn stream(&mut self, stream: SourceStream) -> u32 {
        match self.page.sources.iter().position(|s| *s == stream) {
            Some(i) => i as u32,
            None => {
                self.page.sources.push(stream);
                self.page.sources.len() as u32 - 1
            }
        }
    }

    fn text(&mut self, run: &TextRunRef<'_>) {
        let state = self.state(run.state);
        let start = self.page.glyphs.len() as u32;
        let g = &mut self.page.glyphs;
        for glyph in run.glyphs {
            g.id.push(glyph.id);
            g.x.push(glyph.x);
            g.y.push(glyph.y);
            g.advance.push(glyph.advance);
            g.text_start.push(self.page.text.len() as u32);
            g.source_start.push(glyph.source_start);
            g.source_len.push(glyph.source_len);
            g.how.push(glyph.how);
            self.page.text.push_str(glyph.text);
        }
        let index = self.page.runs.len() as u32;
        self.page.runs.push(TextRun {
            font: run.font,
            size: run.size,
            matrix: run.matrix,
            render: run.render,
            char_spacing: run.char_spacing,
            word_spacing: run.word_spacing,
            h_scale: run.h_scale,
            rise: run.rise,
            vertical: run.vertical,
            glyphs: start..self.page.glyphs.len() as u32,
        });
        if run.render.clips() {
            self.open.last_mut().expect("open list").clip_runs.push(index);
        }
        self.push(ItemKind::Text, index, state, run.source);
    }

    fn path(&mut self, path: &PathRef<'_>) {
        let state = self.state(path.state);
        let (verbs, points) = self.path_rec(path.verbs, path.points);
        let index = self.page.paths.len() as u32;
        self.page.paths.push(PathRec { verbs, points, fill: path.fill, stroke: path.stroke });
        self.push(ItemKind::Path, index, state, path.source);
    }

    fn image(&mut self, image: &ImageRef<'_>) {
        let state = self.state(image.state);
        let data = match image.data {
            ImageDataRef::Resource(id) => ImageData::Resource(id),
            ImageDataRef::Inline { params, data } => {
                let p = self.page.bytes.len() as u32;
                self.page.bytes.extend_from_slice(params);
                let d = self.page.bytes.len() as u32;
                self.page.bytes.extend_from_slice(data);
                ImageData::Inline { params: p..d, data: d..self.page.bytes.len() as u32 }
            }
        };
        let index = self.page.images.len() as u32;
        self.page.images.push(ImageRec { data, stencil: image.stencil, interpolate: image.interpolate });
        self.push(ItemKind::Image, index, state, image.source);
    }

    fn shading(&mut self, shading: &ShadingRef<'_>) {
        let state = self.state(shading.state);
        let index = self.page.shadings.len() as u32;
        self.page.shadings.push(ShadingRec { shading: shading.shading });
        self.push(ItemKind::Shading, index, state, shading.source);
    }

    fn clip(&mut self, clip: ClipChange<'_>) {
        match clip {
            ClipChange::Path { state, verbs, points, rule, source } => {
                let state = self.state(state);
                let (verbs, points) = self.path_rec(verbs, points);
                let index = self.page.paths.len() as u32;
                self.page.paths.push(PathRec { verbs, points, fill: Some(rule), stroke: false });
                self.push(ItemKind::ClipPath, index, state, source);
            }
            ClipChange::Text { state, source } => {
                let state = self.state(state);
                let runs = std::mem::take(&mut self.open.last_mut().expect("open list").clip_runs);
                // Stored as a count followed by the runs.
                let index = self.page.clip_runs.len() as u32;
                self.page.clip_runs.push(runs.len() as u32);
                self.page.clip_runs.extend_from_slice(&runs);
                self.push(ItemKind::ClipText, index, state, source);
            }
            ClipChange::Pop(n) if n > 0 => {
                // The pop takes the state of the item before it: it paints nothing.
                let state = self.last.map_or(0, |(_, id)| id);
                self.push(ItemKind::PopClip, n, state, Source::default());
            }
            ClipChange::Pop(_) => {}
        }
    }

    fn reuse(&mut self, place: &PlaceRef<'_>) -> bool {
        let Some(&list) = self.lists_by_key.get(&place.key) else { return false };
        let state = self.state(place.state);
        let index = self.page.placed.len() as u32;
        self.page.placed.push(Self::placed(place, list));
        self.push(ItemKind::Place, index, state, place.source);
        true
    }

    fn group(&mut self, edge: GroupEdge<'_>) {
        match edge {
            GroupEdge::Begin(place) => {
                let state = self.state(place.state);
                let mut open = Open::new();
                open.place = Some(Self::placed(place, 0));
                open.key = place.key;
                open.place_state = state;
                open.place_source = place.source;
                self.open.push(open);
            }
            GroupEdge::End => self.end_list(),
        }
    }

    fn marked(&mut self, edge: MarkedEdge<'_>) {
        if !self.wants.has(Wants::STRUCTURE) {
            return;
        }
        let open = self.open.last_mut().expect("open list");
        match edge {
            MarkedEdge::Begin { tag, mcid, actual_text, properties } => {
                let index = self.page.marks.len() as u32;
                let start = open.items.len() as u32;
                let parent = open.open_marks.last().copied();
                open.open_marks.push(index);
                open.marks.push(index);
                self.page.marks.push(Mark {
                    tag: String::from_utf8_lossy(tag).into(),
                    list: 0,
                    items: start..start,
                    mcid,
                    actual_text: actual_text.map(Into::into),
                    properties,
                    parent,
                });
            }
            MarkedEdge::End => {
                if let Some(m) = open.open_marks.pop() {
                    self.page.marks[m as usize].items.end = open.items.len() as u32;
                }
            }
        }
    }

    fn problem(&mut self, problem: Problem) {
        self.page.problems.push(problem);
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::model::{Blend, Cap, FillRule, How, Join, Matrix, PlacedKind, ProblemKind, RenderMode, SourceKind, Verb};
    use crate::sink::GlyphRef;

    pub(crate) fn state(version: u64, ctm: Matrix) -> StateRef<'static> {
        StateRef {
            version,
            ctm,
            fill: PaintRef { space: 1, components: &[0.5], pattern: None },
            stroke: PaintRef::default(),
            line_width: 2.0,
            cap: Cap::Round,
            join: Join::Bevel,
            miter_limit: 10.0,
            dash: &[3.0, 1.0],
            dash_phase: 0.0,
            blend: Blend::Multiply,
            fill_alpha: 1.0,
            stroke_alpha: 0.5,
            soft_mask: None,
            intent: 0,
            fill_overprint: false,
            stroke_overprint: false,
            flatness: 1.0,
        }
    }

    pub(crate) fn run<'a>(state: &'a StateRef<'a>, glyphs: &'a [GlyphRef<'a>], render: RenderMode) -> TextRunRef<'a> {
        TextRunRef {
            state,
            font: 7,
            size: 12.0,
            matrix: Matrix::translate(10.0, 20.0),
            render,
            char_spacing: 0.0,
            word_spacing: 0.0,
            h_scale: 1.0,
            rise: 0.0,
            vertical: false,
            glyphs,
            source: Source { stream: 0, start: 5, end: 12 },
        }
    }

    pub(crate) fn glyph(text: &str, x: f32) -> GlyphRef<'_> {
        GlyphRef { id: 3, x, y: 0.0, advance: 0.5, text, how: How::ToUnicode, source_start: 6, source_len: 1 }
    }

    #[test]
    fn builds_items_states_and_lists() {
        let mut b = ModelBuilder::new(Wants::ALL);
        assert_eq!(b.stream(SourceStream { kind: SourceKind::Content, id: 0 }), 0);
        assert_eq!(b.stream(SourceStream { kind: SourceKind::Content, id: 0 }), 0);
        let s = state(1, Matrix::IDENTITY);
        let glyphs = [glyph("H", 0.0), glyph("i", 0.6)];
        b.text(&run(&s, &glyphs, RenderMode::Fill));
        let verbs = [Verb::Move, Verb::Line, Verb::Close];
        let points = [0.0, 0.0, 10.0, 10.0];
        b.path(&PathRef {
            state: &s,
            verbs: &verbs,
            points: &points,
            fill: Some(FillRule::EvenOdd),
            stroke: true,
            source: Source::default(),
        });
        let s2 = state(2, Matrix::translate(1.0, 1.0));
        b.clip(ClipChange::Path { state: &s2, verbs: &verbs, points: &points, rule: FillRule::NonZero, source: Source::default() });
        b.image(&ImageRef {
            state: &s2,
            data: ImageDataRef::Inline { params: b"/W 1", data: b"\xff" },
            stencil: false,
            interpolate: true,
            source: Source::default(),
        });
        b.image(&ImageRef { state: &s2, data: ImageDataRef::Resource(4), stencil: true, interpolate: false, source: Source::default() });
        b.shading(&ShadingRef { state: &s2, shading: 9, source: Source::default() });
        b.clip(ClipChange::Pop(1));
        b.clip(ClipChange::Pop(0));
        b.problem(Problem { kind: ProblemKind::Operands, detail: "x", source: Source::default() });
        let page = b.finish();
        assert_eq!(page.lists.len(), 1);
        let kinds: Vec<ItemKind> = page.list(page.main).iter().map(|i| i.kind).collect();
        use ItemKind::*;
        assert_eq!(kinds, [Text, Path, ClipPath, Image, Image, Shading, PopClip]);
        // Two states: the second shared by everything after the clip.
        assert_eq!(page.states.len(), 2);
        assert_eq!(page.items[3].state, 1);
        assert_eq!(page.values[page.states[0].dash.start as usize..page.states[0].dash.end as usize], [3.0, 1.0]);
        assert_eq!((page.glyph_text(0), page.glyph_text(1)), ("H", "i"));
        assert_eq!(page.runs[0].glyphs, 0..2);
        assert_eq!(page.images[0].data, ImageData::Inline { params: 0..4, data: 4..5 });
        assert_eq!(page.item_sources.len(), page.items.len());
        assert_eq!(page.item_source(0), Some(Source { stream: 0, start: 5, end: 12 }));
        assert_eq!(page.problems.len(), 1);
    }

    #[test]
    fn placed_lists_are_read_once() {
        let mut b = ModelBuilder::new(Wants::TEXT);
        let s = state(1, Matrix::IDENTITY);
        let place = |m: Matrix| PlaceRef {
            state: &s,
            kind: PlacedKind::Form,
            key: 42,
            object: 5,
            matrix: m,
            bbox: Some([0.0, 0.0, 1.0, 1.0]),
            group: None,
            source: Source::default(),
        };
        let first = place(Matrix::translate(0.0, 0.0));
        assert!(!b.reuse(&first));
        b.group(GroupEdge::Begin(&first));
        let glyphs = [glyph("x", 0.0)];
        b.text(&run(&s, &glyphs, RenderMode::Fill));
        b.group(GroupEdge::End);
        let second = place(Matrix::translate(100.0, 0.0));
        assert!(b.reuse(&second));
        let page = b.finish();
        assert_eq!(page.lists.len(), 2);
        let main = page.list(page.main);
        assert_eq!(main.len(), 2);
        assert!(main.iter().all(|i| i.kind == ItemKind::Place));
        assert_eq!(page.placed[0].list, page.placed[1].list);
        assert_eq!(page.placed[1].matrix, Matrix::translate(100.0, 0.0));
        assert_eq!(page.list(page.placed[0].list).len(), 1);
        // Sources weren't asked for.
        assert!(page.item_sources.is_empty());
    }

    #[test]
    fn marks_and_text_clips() {
        let mut b = ModelBuilder::new(Wants::ALL);
        let s = state(1, Matrix::IDENTITY);
        b.marked(MarkedEdge::Begin { tag: b"Span", mcid: Some(3), actual_text: Some("fi"), properties: None });
        b.marked(MarkedEdge::Begin { tag: b"Inner", mcid: None, actual_text: None, properties: Some(1) });
        let glyphs = [glyph("f", 0.0)];
        b.text(&run(&s, &glyphs, RenderMode::Clip));
        b.marked(MarkedEdge::End);
        b.text(&run(&s, &glyphs, RenderMode::FillClip));
        b.clip(ClipChange::Text { state: &s, source: Source::default() });
        b.marked(MarkedEdge::End);
        b.marked(MarkedEdge::End);
        // Left open: closed at the end.
        b.marked(MarkedEdge::Begin { tag: b"Open", mcid: None, actual_text: None, properties: None });
        b.text(&run(&s, &glyphs, RenderMode::Fill));
        let page = b.finish();
        assert_eq!(page.marks.len(), 3);
        assert_eq!((page.marks[0].items.clone(), page.marks[0].mcid, page.marks[0].actual_text.as_deref()), (0..3, Some(3), Some("fi")));
        assert_eq!((page.marks[1].items.clone(), page.marks[1].parent), (0..1, Some(0)));
        assert_eq!(page.marks[2].items, 3..4);
        assert_eq!(page.clip_runs, [2, 0, 1]);
        assert_eq!(page.items[2].kind, ItemKind::ClipText);
    }

    #[test]
    fn structure_is_skipped_when_not_wanted() {
        let mut b = ModelBuilder::new(Wants::TEXT);
        b.marked(MarkedEdge::Begin { tag: b"P", mcid: Some(0), actual_text: None, properties: None });
        b.marked(MarkedEdge::End);
        // An end without a begin, and lists ended that never began, are harmless.
        b.group(GroupEdge::End);
        assert!(b.finish().marks.is_empty());
    }
}
