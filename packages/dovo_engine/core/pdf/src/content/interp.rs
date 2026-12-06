//! The content-stream interpreter (ISO 32000-2 §8, §9, §14.6): one pass over a page's operators
//! that feeds a [`Sink`] and builds only what the sink wants.
//!
//! Damage never ends a page: an operator with wrong operands is skipped, garbage clears the
//! operands and reading goes on at the next operator, unbalanced saves, text objects and marked
//! content are closed at the end of their stream. Only a limit (operators, glyphs, path points)
//! ends a page early. Each is reported to the sink as a problem.

use std::collections::HashMap;
use std::hash::{DefaultHasher, Hash, Hasher};
use std::rc::Rc;
use std::sync::Arc;

use dovo_page::model::{Blend, Cap, FillRule, GroupAttrs, How, Join, Matrix, PlacedKind, Problem, ProblemKind, RenderMode, Source, Verb};
use dovo_page::sink::{
    ClipChange, GlyphRef, GroupEdge, ImageDataRef, ImageRef, MarkedEdge, PaintRef, PathRef, PlaceRef, ShadingRef, Sink, StateRef,
    TextRunRef, Wants,
};

use super::font::PdfFont;
use super::lexer::{self, OpLexer, Operand, StrBytes, Token};
use super::resources::{self, ResourceCache};
use crate::colour::ColourSpace;
use crate::document::Document;
use crate::object::{Dict, Name, Object, Ref, Stream};
use crate::parser::Parser;

/// Operands one operator may take; past this the operands are garbage.
const MAX_OPERANDS: usize = 64;
/// Nested saves (`q`) kept; deeper ones are counted and matched, not stored.
const MAX_SAVES: usize = 256;
/// Nested forms.
const MAX_FORMS: usize = 32;
/// Per page.
const MAX_OPERATORS: u64 = 50_000_000;
const MAX_GLYPHS: u64 = 8_000_000;
const MAX_POINTS: u64 = 32_000_000;
/// Problems kept per page (a page of garbage would otherwise list every byte).
const MAX_PROBLEMS: u32 = 256;
/// Colour components (DeviceN's limit).
const MAX_COMPONENTS: usize = 32;

/// A colour: its space's id, components and pattern.
#[derive(Clone, Copy, Debug, PartialEq)]
struct Colour {
    space: u32,
    n: u8,
    c: [f32; MAX_COMPONENTS],
    pattern: Option<u32>,
}

impl Colour {
    fn new(space: u32, values: &[f32]) -> Colour {
        let mut c = [0.0; MAX_COMPONENTS];
        let n = values.len().min(MAX_COMPONENTS);
        c[..n].copy_from_slice(&values[..n]);
        Colour { space, n: n as u8, c, pattern: None }
    }

    fn paint(&self) -> PaintRef<'_> {
        PaintRef { space: self.space, components: &self.c[..self.n as usize], pattern: self.pattern }
    }
}

/// The graphics state (ISO 32000-2 §8.4), text state included.
#[derive(Clone)]
struct GState {
    /// Changes whenever a field a [`StateRef`] shows changes.
    version: u64,
    ctm: Matrix,
    fill: Colour,
    stroke: Colour,
    /// The selected spaces, when colour is wanted (their component counts).
    fill_space: Option<Arc<ColourSpace>>,
    stroke_space: Option<Arc<ColourSpace>>,
    line_width: f32,
    cap: Cap,
    join: Join,
    miter_limit: f32,
    dash: Rc<[f32]>,
    dash_phase: f32,
    blend: Blend,
    fill_alpha: f32,
    stroke_alpha: f32,
    soft_mask: Option<u32>,
    intent: u8,
    fill_overprint: bool,
    stroke_overprint: bool,
    flatness: f32,
    font: Option<Loaded<PdfFont>>,
    size: f32,
    char_spacing: f32,
    word_spacing: f32,
    /// `Tz` as a fraction.
    h_scale: f32,
    leading: f32,
    render: RenderMode,
    rise: f32,
    /// Clips added at this save level and below (the sink is told to pop them on restore).
    clips: u32,
}

impl GState {
    fn new(ctm: Matrix) -> GState {
        GState {
            version: 0,
            ctm,
            fill: Colour::new(resources::DEVICE_GRAY, &[0.0]),
            stroke: Colour::new(resources::DEVICE_GRAY, &[0.0]),
            fill_space: None,
            stroke_space: None,
            line_width: 1.0,
            cap: Cap::Butt,
            join: Join::Miter,
            miter_limit: 10.0,
            dash: Rc::from([]),
            dash_phase: 0.0,
            blend: Blend::Normal,
            fill_alpha: 1.0,
            stroke_alpha: 1.0,
            soft_mask: None,
            intent: 0,
            fill_overprint: false,
            stroke_overprint: false,
            flatness: 1.0,
            font: None,
            size: 0.0,
            char_spacing: 0.0,
            word_spacing: 0.0,
            h_scale: 1.0,
            leading: 0.0,
            render: RenderMode::Fill,
            rise: 0.0,
            clips: 0,
        }
    }

    fn state(&self) -> StateRef<'_> {
        StateRef {
            version: self.version,
            ctm: self.ctm,
            fill: self.fill.paint(),
            stroke: self.stroke.paint(),
            line_width: self.line_width,
            cap: self.cap,
            join: self.join,
            miter_limit: self.miter_limit,
            dash: &self.dash,
            dash_phase: self.dash_phase,
            blend: self.blend,
            fill_alpha: self.fill_alpha,
            stroke_alpha: self.stroke_alpha,
            soft_mask: self.soft_mask,
            intent: self.intent,
            fill_overprint: self.fill_overprint,
            stroke_overprint: self.stroke_overprint,
            flatness: self.flatness,
        }
    }

    /// What a form inherits, without the CTM (a form's list is in its own space).
    fn inherited(&self) -> u64 {
        let mut h = DefaultHasher::new();
        let f = |v: f32| v.to_bits();
        for c in [&self.fill, &self.stroke] {
            (c.space, c.pattern, c.n).hash(&mut h);
            c.c[..c.n as usize].iter().for_each(|&v| f(v).hash(&mut h));
        }
        for v in [self.line_width, self.miter_limit, self.dash_phase, self.fill_alpha, self.stroke_alpha, self.flatness] {
            f(v).hash(&mut h);
        }
        self.dash.iter().for_each(|&v| f(v).hash(&mut h));
        (self.cap as u8, self.join as u8, self.blend as u8, self.soft_mask, self.intent, self.fill_overprint, self.stroke_overprint)
            .hash(&mut h);
        self.font.as_ref().map(|f| f.0).hash(&mut h);
        for v in [self.size, self.char_spacing, self.word_spacing, self.h_scale, self.leading, self.rise] {
            f(v).hash(&mut h);
        }
        (self.render as u8).hash(&mut h);
        h.finish()
    }
}

/// Where the bytes of the stream being read came from: a page's contents are its parts joined,
/// each part a source stream of its own.
pub(crate) struct Parts {
    /// (offset in the joined data, the sink's index of the part's stream)
    parts: Vec<(u32, u32)>,
}

impl Parts {
    pub(crate) fn new(parts: Vec<(u32, u32)>) -> Parts {
        Parts { parts }
    }

    fn part(&self, at: usize) -> usize {
        self.parts.partition_point(|p| p.0 as usize <= at).saturating_sub(1)
    }

    /// The source of the bytes `start..end` of the joined data, cut at the part `start` is in.
    fn source(&self, start: usize, end: usize) -> Source {
        let Some(&(base, stream)) = self.parts.get(self.part(start)) else { return Source::default() };
        let next = self.parts.get(self.part(start) + 1).map_or(u32::MAX, |p| p.0);
        let end = (end as u32).min(next).max(start as u32);
        Source { stream, start: start as u32 - base, end: end - base }
    }

    /// The offset of the part holding `at`, for offsets inside one token.
    fn base(&self, at: usize) -> u32 {
        self.parts.get(self.part(at)).map_or(0, |p| p.0)
    }
}

/// A loaded resource and its id.
type Loaded<T> = (u32, Arc<T>);
/// What a resource name gave, looked up once per scope (none: missing or broken).
type Found<T> = Vec<(Box<[u8]>, Option<Loaded<T>>)>;

/// A resource dictionary with what has been looked up in it.
pub(crate) struct Scope {
    dict: Dict,
    serial: u64,
    fonts: Found<PdfFont>,
    spaces: Found<ColourSpace>,
}

/// A marked-content sequence being read.
struct MarkFrame {
    actual: Option<String>,
    /// Whether its replacement text went to a glyph already.
    used: bool,
}

/// A glyph being set, before the run is handed to the sink.
#[derive(Clone, Copy)]
struct Glyph {
    id: u16,
    x: f32,
    y: f32,
    advance: f32,
    text: (u32, u32),
    source_start: u32,
    source_len: u8,
    how: How,
}

/// The path being built.
#[derive(Default)]
struct PathBuild {
    verbs: Vec<Verb>,
    points: Vec<f32>,
    current: Option<(f32, f32)>,
    start: (f32, f32),
    /// Where its first operator's operands begin.
    source: Option<usize>,
}

impl PathBuild {
    fn clear(&mut self) {
        self.verbs.clear();
        self.points.clear();
        self.current = None;
        self.source = None;
    }
}

/// One page's reading.
pub(crate) struct Interp<'a, S: Sink + ?Sized> {
    doc: &'a Document,
    cache: &'a ResourceCache,
    sink: &'a mut S,
    wants: Wants,
    /// Paths are built (painted or clipping).
    geometry: bool,
    style: bool,
    gs: GState,
    saved: Vec<GState>,
    /// Saves past [`MAX_SAVES`] still to be matched by a restore.
    lost_saves: u32,
    version: u64,
    tm: Matrix,
    tlm: Matrix,
    in_text: bool,
    /// A run in a clipping render mode was shown in this text object.
    text_clip: bool,
    path: PathBuild,
    pending_clip: Option<FillRule>,
    marks: Vec<MarkFrame>,
    compat: u32,
    operators: u64,
    glyph_count: u64,
    point_count: u64,
    problems: u32,
    stopped: bool,
    /// The forms being read, for cycles.
    forms: Vec<Ref>,
    form_data: HashMap<Ref, (Rc<[u8]>, u32)>,
    scopes: u64,
    fallback: Option<Option<Loaded<PdfFont>>>,
    // Scratch, kept between runs.
    glyphs: Vec<Glyph>,
    refs: Vec<GlyphRef<'static>>,
    text: String,
    bytes: Vec<u8>,
    offsets: Vec<(u32, u8)>,
}

/// Reuses a vector's allocation for references of another lifetime (the same layout, so the
/// collect keeps the allocation).
fn recycle<'x>(mut v: Vec<GlyphRef<'_>>) -> Vec<GlyphRef<'x>> {
    v.clear();
    v.into_iter().map(|_| unreachable!()).collect()
}

fn num(o: &Operand<'_>) -> Option<f32> {
    o.number().map(|n| n as f32)
}

impl<'a, S: Sink + ?Sized> Interp<'a, S> {
    pub(crate) fn new(doc: &'a Document, cache: &'a ResourceCache, sink: &'a mut S, ctm: Matrix) -> Interp<'a, S> {
        let wants = sink.wants();
        Interp {
            doc,
            cache,
            sink,
            wants,
            geometry: wants.any(Wants::PATHS | Wants::IMAGES | Wants::SHADINGS),
            style: wants.has(Wants::STYLE),
            gs: GState::new(ctm),
            saved: Vec::new(),
            lost_saves: 0,
            version: 0,
            tm: Matrix::IDENTITY,
            tlm: Matrix::IDENTITY,
            in_text: false,
            text_clip: false,
            path: PathBuild::default(),
            pending_clip: None,
            marks: Vec::new(),
            compat: 0,
            operators: 0,
            glyph_count: 0,
            point_count: 0,
            problems: 0,
            stopped: false,
            forms: Vec::new(),
            form_data: HashMap::new(),
            scopes: 0,
            fallback: None,
            glyphs: Vec::new(),
            refs: Vec::new(),
            text: String::new(),
            bytes: Vec::new(),
            offsets: Vec::new(),
        }
    }

    pub(crate) fn scope(&mut self, dict: Dict) -> Scope {
        self.scopes += 1;
        Scope { dict, serial: self.scopes, fonts: Vec::new(), spaces: Vec::new() }
    }

    pub(crate) fn problem(&mut self, kind: ProblemKind, detail: &'static str, source: Source) {
        if self.problems < MAX_PROBLEMS {
            self.problems += 1;
            self.sink.problem(Problem { kind, detail, source });
        }
    }

    fn bump(&mut self) {
        self.version += 1;
        self.gs.version = self.version;
    }

    /// Reads a page's joined contents and closes what they left open.
    pub(crate) fn page(&mut self, data: &[u8], parts: &Parts, scope: &mut Scope) {
        self.bump();
        self.run(data, parts, scope);
        let end = parts.source(data.len(), data.len());
        self.unwind(0, 0, end);
        if self.geometry && self.gs.clips > 0 {
            self.sink.clip(ClipChange::Pop(self.gs.clips));
            self.gs.clips = 0;
        }
    }

    /// Closes saves above `saves` and marked content above `marks`.
    fn unwind(&mut self, saves: usize, marks: usize, at: Source) {
        if self.in_text {
            self.problem(ProblemKind::Unbalanced, "a text object without its end", at);
            self.end_text(at);
        }
        if self.saved.len() > saves || self.lost_saves > 0 {
            self.problem(ProblemKind::Unbalanced, "a save without its restore", at);
            self.lost_saves = 0;
            while self.saved.len() > saves {
                self.restore();
            }
        }
        if self.marks.len() > marks {
            self.problem(ProblemKind::Unbalanced, "marked content without its end", at);
            while self.marks.len() > marks {
                self.end_marked();
            }
        }
    }

    fn run(&mut self, data: &[u8], parts: &Parts, scope: &mut Scope) {
        let mut lx = OpLexer::new(data);
        let mut ops = [Operand::Null; MAX_OPERANDS];
        let mut n = 0;
        let mut first = None;
        while let Some((tok, at)) = lx.next() {
            match tok {
                Token::Operand(o) => {
                    if n == MAX_OPERANDS {
                        self.problem(ProblemKind::Operands, "too many operands", parts.source(at, lx.pos()));
                        n = 0;
                        first = None;
                    }
                    ops[n] = o;
                    n += 1;
                    first.get_or_insert(at);
                }
                Token::Garbage => {
                    self.problem(ProblemKind::Garbage, "bytes that start no token", parts.source(at, lx.pos()));
                    n = 0;
                    first = None;
                }
                Token::Operator(op) => {
                    let start = first.take().unwrap_or(at);
                    self.operators += 1;
                    if self.operators > MAX_OPERATORS {
                        self.stop("operators", parts.source(at, lx.pos()));
                    } else {
                        self.operator(op, &ops[..n], start, &mut lx, parts, scope);
                    }
                    n = 0;
                    if self.stopped {
                        return;
                    }
                }
            }
        }
    }

    fn stop(&mut self, detail: &'static str, at: Source) {
        if !self.stopped {
            self.problem(ProblemKind::Limit, detail, at);
            self.stopped = true;
        }
    }

    /// One operator. `start` is where its operands begin.
    fn operator(&mut self, op: &[u8], a: &[Operand<'_>], start: usize, lx: &mut OpLexer<'_>, parts: &Parts, scope: &mut Scope) {
        let src = parts.source(start, lx.pos());
        // Takes the last `N` operands as numbers; too few or the wrong type skips the operator.
        macro_rules! nums {
            ($n:literal) => {{
                match self.numbers::<$n>(a, src) {
                    Some(v) => v,
                    None => return,
                }
            }};
        }
        match op {
            // Graphics state.
            b"q" => self.save(src),
            b"Q" => {
                if self.lost_saves > 0 {
                    self.lost_saves -= 1;
                } else if self.saved.is_empty() {
                    self.problem(ProblemKind::Unbalanced, "a restore without its save", src);
                } else {
                    self.restore();
                }
            }
            b"cm" => {
                let [a0, b, c, d, e, f] = nums!(6);
                let m = Matrix::new(a0, b, c, d, e, f);
                self.gs.ctm = m.then(&self.gs.ctm);
                self.bump();
            }
            b"w" => {
                let [w] = nums!(1);
                self.gs.line_width = w as f32;
                self.bump();
            }
            b"J" => {
                let [c] = nums!(1);
                self.gs.cap = match c as i64 {
                    1 => Cap::Round,
                    2 => Cap::Square,
                    _ => Cap::Butt,
                };
                self.bump();
            }
            b"j" => {
                let [j] = nums!(1);
                self.gs.join = match j as i64 {
                    1 => Join::Round,
                    2 => Join::Bevel,
                    _ => Join::Miter,
                };
                self.bump();
            }
            b"M" => {
                let [m] = nums!(1);
                self.gs.miter_limit = m as f32;
                self.bump();
            }
            b"d" => match a {
                [.., Operand::Array { raw, .. }, phase] if phase.number().is_some() => {
                    self.gs.dash = dash_array(raw).into();
                    self.gs.dash_phase = num(phase).unwrap_or(0.0);
                    self.bump();
                }
                _ => self.problem(ProblemKind::Operands, "d", src),
            },
            b"ri" => match a.last() {
                Some(Operand::Name(n)) => {
                    self.gs.intent = intent(&lexer::name(n));
                    self.bump();
                }
                _ => self.problem(ProblemKind::Operands, "ri", src),
            },
            b"i" => {
                let [f] = nums!(1);
                self.gs.flatness = f as f32;
                self.bump();
            }
            b"gs" => match a.last() {
                Some(Operand::Name(n)) => self.ext_gstate(&lexer::name(n), scope, src),
                _ => self.problem(ProblemKind::Operands, "gs", src),
            },

            // Paths.
            b"m" => {
                let [x, y] = nums!(2);
                self.path_start(start);
                self.move_to(x as f32, y as f32, src);
            }
            b"l" => {
                let [x, y] = nums!(2);
                self.path_start(start);
                self.line_to(x as f32, y as f32, src);
            }
            b"c" => {
                let [x1, y1, x2, y2, x3, y3] = nums!(6);
                self.path_start(start);
                self.curve(x1 as f32, y1 as f32, x2 as f32, y2 as f32, x3 as f32, y3 as f32, src);
            }
            b"v" => {
                let [x2, y2, x3, y3] = nums!(4);
                self.path_start(start);
                let (x1, y1) = self.path.current.unwrap_or((x2 as f32, y2 as f32));
                self.curve(x1, y1, x2 as f32, y2 as f32, x3 as f32, y3 as f32, src);
            }
            b"y" => {
                let [x1, y1, x3, y3] = nums!(4);
                self.path_start(start);
                self.curve(x1 as f32, y1 as f32, x3 as f32, y3 as f32, x3 as f32, y3 as f32, src);
            }
            b"h" => self.close_path(),
            b"re" => {
                let [x, y, w, h] = nums!(4);
                self.path_start(start);
                let (x, y, w, h) = (x as f32, y as f32, w as f32, h as f32);
                self.move_to(x, y, src);
                self.line_to(x + w, y, src);
                self.line_to(x + w, y + h, src);
                self.line_to(x, y + h, src);
                self.close_path();
            }
            b"S" => self.paint(None, true, false, start, parts, lx.pos()),
            b"s" => self.paint(None, true, true, start, parts, lx.pos()),
            b"f" | b"F" => self.paint(Some(FillRule::NonZero), false, false, start, parts, lx.pos()),
            b"f*" => self.paint(Some(FillRule::EvenOdd), false, false, start, parts, lx.pos()),
            b"B" => self.paint(Some(FillRule::NonZero), true, false, start, parts, lx.pos()),
            b"B*" => self.paint(Some(FillRule::EvenOdd), true, false, start, parts, lx.pos()),
            b"b" => self.paint(Some(FillRule::NonZero), true, true, start, parts, lx.pos()),
            b"b*" => self.paint(Some(FillRule::EvenOdd), true, true, start, parts, lx.pos()),
            b"n" => self.paint(None, false, false, start, parts, lx.pos()),
            b"W" => self.pending_clip = Some(FillRule::NonZero),
            b"W*" => self.pending_clip = Some(FillRule::EvenOdd),

            // Text objects and state.
            b"BT" => {
                if self.in_text {
                    self.problem(ProblemKind::Unbalanced, "a text object inside another", src);
                    self.end_text(src);
                }
                self.in_text = true;
                self.text_clip = false;
                self.tm = Matrix::IDENTITY;
                self.tlm = Matrix::IDENTITY;
            }
            b"ET" => {
                if self.in_text {
                    self.end_text(src);
                } else {
                    self.problem(ProblemKind::Unbalanced, "a text object's end without its start", src);
                }
            }
            b"Tc" => self.gs.char_spacing = nums!(1)[0] as f32,
            b"Tw" => self.gs.word_spacing = nums!(1)[0] as f32,
            b"Tz" => self.gs.h_scale = nums!(1)[0] as f32 / 100.0,
            b"TL" => self.gs.leading = nums!(1)[0] as f32,
            b"Ts" => self.gs.rise = nums!(1)[0] as f32,
            b"Tr" => {
                let [r] = nums!(1);
                match RenderMode::from_code(r as i64) {
                    Some(r) => self.gs.render = r,
                    None => self.problem(ProblemKind::Operands, "Tr", src),
                }
            }
            b"Tf" => match a {
                [.., Operand::Name(n), size] if size.number().is_some() => {
                    self.gs.font = self.font(&lexer::name(n), scope, src);
                    self.gs.size = num(size).unwrap_or(0.0);
                }
                _ => self.problem(ProblemKind::Operands, "Tf", src),
            },
            b"Td" => {
                let [x, y] = nums!(2);
                self.move_text(x, y);
            }
            b"TD" => {
                let [x, y] = nums!(2);
                self.gs.leading = -y as f32;
                self.move_text(x, y);
            }
            b"Tm" => {
                let [a0, b, c, d, e, f] = nums!(6);
                self.tm = Matrix::new(a0, b, c, d, e, f);
                self.tlm = self.tm;
            }
            b"T*" => self.move_text(0.0, -self.gs.leading as f64),

            // Text showing.
            b"Tj" => match a.last() {
                Some(&Operand::Str { raw, hex, at }) => {
                    self.begin_run();
                    let mut pen = (0.0, 0.0);
                    self.set_string(raw, hex, at, &mut pen, parts);
                    self.end_run(pen, src);
                }
                _ => self.problem(ProblemKind::Operands, "Tj", src),
            },
            b"'" => match a.last() {
                Some(&Operand::Str { raw, hex, at }) => {
                    self.move_text(0.0, -self.gs.leading as f64);
                    self.begin_run();
                    let mut pen = (0.0, 0.0);
                    self.set_string(raw, hex, at, &mut pen, parts);
                    self.end_run(pen, src);
                }
                _ => self.problem(ProblemKind::Operands, "'", src),
            },
            b"\"" => match a {
                [.., aw, ac, Operand::Str { raw, hex, at }] if aw.number().is_some() && ac.number().is_some() => {
                    self.gs.word_spacing = num(aw).unwrap_or(0.0);
                    self.gs.char_spacing = num(ac).unwrap_or(0.0);
                    self.move_text(0.0, -self.gs.leading as f64);
                    self.begin_run();
                    let mut pen = (0.0, 0.0);
                    self.set_string(raw, *hex, *at, &mut pen, parts);
                    self.end_run(pen, src);
                }
                _ => self.problem(ProblemKind::Operands, "\"", src),
            },
            b"TJ" => match a.last() {
                Some(&Operand::Array { raw, at }) => {
                    self.begin_run();
                    let mut pen = (0.0f32, 0.0f32);
                    let mut items = OpLexer::new(raw);
                    while let Some((t, _)) = items.next() {
                        match t {
                            Token::Operand(Operand::Str { raw, hex, at: a }) => self.set_string(raw, hex, at + a, &mut pen, parts),
                            Token::Operand(Operand::Number(n)) => {
                                let d = n as f32 / 1000.0 * self.gs.size;
                                if self.gs.font.as_ref().is_some_and(|f| f.1.vertical) {
                                    pen.1 -= d;
                                } else {
                                    pen.0 -= d * self.gs.h_scale;
                                }
                            }
                            _ => {}
                        }
                    }
                    self.end_run(pen, src);
                }
                _ => self.problem(ProblemKind::Operands, "TJ", src),
            },

            // Type 3 glyph metrics: read with the glyph's procedure.
            b"d0" | b"d1" => {}

            // Colour.
            b"CS" | b"cs" => match a.last() {
                Some(Operand::Name(n)) => {
                    if self.style {
                        self.set_space(op == b"CS", &lexer::name(n), scope, src);
                    }
                }
                _ => self.problem(ProblemKind::Operands, "cs", src),
            },
            b"SC" | b"SCN" | b"sc" | b"scn" => {
                if self.style {
                    self.set_colour(op[0] == b'S', a, scope, src);
                }
            }
            b"G" | b"g" => {
                let [g] = nums!(1);
                self.device_colour(op == b"G", resources::DEVICE_GRAY, &[g as f32]);
            }
            b"RG" | b"rg" => {
                let [r, g, b] = nums!(3);
                self.device_colour(op == b"RG", resources::DEVICE_RGB, &[r as f32, g as f32, b as f32]);
            }
            b"K" | b"k" => {
                let [c, m, y, k] = nums!(4);
                self.device_colour(op == b"K", resources::DEVICE_CMYK, &[c as f32, m as f32, y as f32, k as f32]);
            }

            // Shadings, images, forms.
            b"sh" => match a.last() {
                Some(Operand::Name(n)) => {
                    if self.wants.has(Wants::SHADINGS) {
                        match self.lookup(&scope.dict, b"Shading", &lexer::name(n)) {
                            Some((r, _)) => {
                                let shading = self.object_id(r);
                                let st = self.gs.state();
                                self.sink.shading(&ShadingRef { state: &st, shading, source: src });
                            }
                            None => self.problem(ProblemKind::Resource, "shading", src),
                        }
                    }
                }
                _ => self.problem(ProblemKind::Operands, "sh", src),
            },
            b"BI" => {
                let image = lx.inline_image(inline_length);
                let src = parts.source(start, lx.pos());
                match image {
                    Some((params, data)) => {
                        if self.wants.has(Wants::IMAGES) {
                            let interpolate = inline_flag(params, &[b"I", b"Interpolate"]);
                            let stencil = inline_flag(params, &[b"IM", b"ImageMask"]);
                            let st = self.gs.state();
                            self.sink.image(&ImageRef {
                                state: &st,
                                data: ImageDataRef::Inline { params, data },
                                stencil,
                                interpolate,
                                source: src,
                            });
                        }
                    }
                    None => self.problem(ProblemKind::Stream, "an inline image without its end", src),
                }
            }
            b"ID" | b"EI" => self.problem(ProblemKind::Garbage, "inline image data outside BI", src),
            b"Do" => match a.last() {
                Some(Operand::Name(n)) => self.xobject(&lexer::name(n), scope, src),
                _ => self.problem(ProblemKind::Operands, "Do", src),
            },

            // Marked content.
            b"MP" | b"DP" => {}
            b"BMC" => match a.last() {
                Some(Operand::Name(tag)) => self.begin_marked(&lexer::name(tag), None, scope),
                _ => self.problem(ProblemKind::Operands, "BMC", src),
            },
            b"BDC" => match a {
                [.., Operand::Name(tag), props] => {
                    let props = *props;
                    self.begin_marked(&lexer::name(tag), Some(props), scope);
                }
                _ => self.problem(ProblemKind::Operands, "BDC", src),
            },
            b"EMC" => {
                if self.marks.is_empty() {
                    self.problem(ProblemKind::Unbalanced, "a marked-content end without its start", src);
                } else {
                    self.end_marked();
                }
            }

            // Compatibility sections.
            b"BX" => self.compat += 1,
            b"EX" => self.compat = self.compat.saturating_sub(1),

            _ => {
                if self.compat == 0 {
                    self.problem(ProblemKind::UnknownOperator, "an operator this version of PDF doesn't have", src);
                }
            }
        }
    }

    /// The last `N` operands as numbers.
    fn numbers<const N: usize>(&mut self, a: &[Operand<'_>], src: Source) -> Option<[f64; N]> {
        if a.len() >= N {
            let tail = &a[a.len() - N..];
            if tail.iter().all(|o| o.number().is_some()) {
                if a.len() > N {
                    self.problem(ProblemKind::Operands, "extra operands", src);
                }
                return Some(std::array::from_fn(|i| tail[i].number().unwrap_or(0.0)));
            }
        }
        self.problem(ProblemKind::Operands, "missing or wrong operands", src);
        None
    }

    fn save(&mut self, src: Source) {
        if self.saved.len() >= MAX_SAVES {
            if self.lost_saves == 0 {
                self.problem(ProblemKind::Unbalanced, "saves nested too deep", src);
            }
            self.lost_saves += 1;
        } else {
            self.saved.push(self.gs.clone());
        }
    }

    fn restore(&mut self) {
        let Some(old) = self.saved.pop() else { return };
        let pop = self.gs.clips.saturating_sub(old.clips);
        if pop > 0 && self.geometry {
            self.sink.clip(ClipChange::Pop(pop));
        }
        self.gs = old;
    }

    fn ext_gstate(&mut self, name: &[u8], scope: &mut Scope, src: Source) {
        let Some((_, Object::Dict(d))) = self.lookup(&scope.dict, b"ExtGState", name) else {
            self.problem(ProblemKind::Resource, "graphics state", src);
            return;
        };
        let doc = self.doc;
        let f = |k: &[u8]| d.get(k).and_then(|o| doc.resolve(o).ok()).and_then(|o| o.as_f64()).map(|v| v as f32);
        if let Some(Object::Array(font)) = d.get(b"Font").and_then(|o| doc.resolve(o).ok())
            && let [fref, size] = font.as_slice()
        {
            let r = fref.as_ref();
            match doc.resolve_dict(fref).ok().flatten().map(|fd| self.cache.font(doc, r, &fd)) {
                Some(Ok(font)) => self.gs.font = Some(font),
                _ => {
                    self.problem(ProblemKind::Resource, "font", src);
                    self.gs.font = self.fallback();
                }
            }
            self.gs.size = size.as_f64().unwrap_or(0.0) as f32;
        }
        if !self.style && !self.geometry {
            return;
        }
        if let Some(v) = f(b"LW") {
            self.gs.line_width = v;
        }
        if let Some(v) = f(b"LC") {
            self.gs.cap = [Cap::Butt, Cap::Round, Cap::Square][(v as usize).min(2)];
        }
        if let Some(v) = f(b"LJ") {
            self.gs.join = [Join::Miter, Join::Round, Join::Bevel][(v as usize).min(2)];
        }
        if let Some(v) = f(b"ML") {
            self.gs.miter_limit = v;
        }
        if let Some(v) = f(b"FL") {
            self.gs.flatness = v;
        }
        if let Some(v) = f(b"CA") {
            self.gs.stroke_alpha = v.clamp(0.0, 1.0);
        }
        if let Some(v) = f(b"ca") {
            self.gs.fill_alpha = v.clamp(0.0, 1.0);
        }
        if let Some(Object::Array(dash)) = d.get(b"D").and_then(|o| doc.resolve(o).ok())
            && let [Object::Array(lengths), phase] = dash.as_slice()
        {
            self.gs.dash = lengths.iter().filter_map(|v| v.as_f64().map(|v| v as f32)).collect::<Vec<_>>().into();
            self.gs.dash_phase = phase.as_f64().unwrap_or(0.0) as f32;
        }
        if let Some(n) = d.get_name(b"RI") {
            self.gs.intent = intent(n);
        }
        if let Some(op) = d.get(b"OP").and_then(Object::as_bool) {
            self.gs.stroke_overprint = op;
            self.gs.fill_overprint = op;
        }
        if let Some(op) = d.get(b"op").and_then(Object::as_bool) {
            self.gs.fill_overprint = op;
        }
        match d.get(b"BM").and_then(|o| doc.resolve(o).ok()) {
            Some(Object::Name(n)) => self.gs.blend = blend(n.as_bytes()).unwrap_or(Blend::Normal),
            // An array: the first mode this reader knows.
            Some(Object::Array(a)) => self.gs.blend = a.iter().find_map(|n| n.as_name().and_then(blend)).unwrap_or(Blend::Normal),
            _ => {}
        }
        match d.get(b"SMask") {
            Some(Object::Name(n)) if n.as_bytes() == b"None" => self.gs.soft_mask = None,
            Some(Object::Ref(r)) => self.gs.soft_mask = Some(self.cache.id(*r)),
            Some(Object::Dict(_)) => self.gs.soft_mask = Some(self.cache.direct_id()),
            _ => {}
        }
        self.bump();
    }

    /// A resource: its reference (when indirect) and value.
    fn lookup(&self, res: &Dict, category: &[u8], name: &[u8]) -> Option<(Option<Ref>, Object)> {
        let sub = self.doc.resolve_dict(res.get(category)?).ok()??;
        let o = sub.get(name)?;
        let v = self.doc.resolve(o).ok()?;
        (!v.is_null()).then(|| (o.as_ref(), v))
    }

    /// An id for a resource: stable for an indirect object, new for a direct one.
    fn object_id(&self, r: Option<Ref>) -> u32 {
        r.map_or_else(|| self.cache.direct_id(), |r| self.cache.id(r))
    }

    /// The font that stands in for a missing or broken one, so its text keeps its places.
    fn fallback(&mut self) -> Option<Loaded<PdfFont>> {
        if let Some(f) = &self.fallback {
            return f.clone();
        }
        let mut d = Dict::new();
        d.set(b"Subtype", Object::Name(Name::new(b"Type1")));
        d.set(b"BaseFont", Object::Name(Name::new(b"Helvetica")));
        let f = self.cache.font(self.doc, None, &d).ok();
        self.fallback = Some(f.clone());
        f
    }

    fn font(&mut self, name: &[u8], scope: &mut Scope, src: Source) -> Option<Loaded<PdfFont>> {
        let found = match scope.fonts.iter().find(|f| &*f.0 == name) {
            Some((_, f)) => f.clone(),
            None => {
                let f = match self.lookup(&scope.dict, b"Font", name) {
                    Some((r, Object::Dict(d))) => self.cache.font(self.doc, r, &d).ok(),
                    _ => None,
                };
                scope.fonts.push((name.into(), f.clone()));
                f
            }
        };
        found.or_else(|| {
            self.problem(ProblemKind::Resource, "font", src);
            self.fallback()
        })
    }

    // Paths.

    fn path_start(&mut self, start: usize) {
        self.path.source.get_or_insert(start);
    }

    fn add_points(&mut self, verb: Verb, p: &[f32], src: Source) {
        self.point_count += p.len() as u64 / 2;
        if self.point_count > MAX_POINTS {
            self.stop("path points", src);
            return;
        }
        self.path.verbs.push(verb);
        self.path.points.extend_from_slice(p);
    }

    fn move_to(&mut self, x: f32, y: f32, src: Source) {
        self.path.current = Some((x, y));
        self.path.start = (x, y);
        if self.geometry {
            // A move after a move replaces it.
            if self.path.verbs.last() == Some(&Verb::Move) {
                let n = self.path.points.len();
                self.path.points[n - 2..].copy_from_slice(&[x, y]);
            } else {
                self.add_points(Verb::Move, &[x, y], src);
            }
        }
    }

    fn line_to(&mut self, x: f32, y: f32, src: Source) {
        if self.path.current.is_none() {
            // A line with no current point starts the path there.
            self.move_to(x, y, src);
            return;
        }
        self.path.current = Some((x, y));
        if self.geometry {
            self.add_points(Verb::Line, &[x, y], src);
        }
    }

    #[allow(clippy::too_many_arguments)]
    fn curve(&mut self, x1: f32, y1: f32, x2: f32, y2: f32, x3: f32, y3: f32, src: Source) {
        if self.path.current.is_none() {
            self.move_to(x1, y1, src);
        }
        self.path.current = Some((x3, y3));
        if self.geometry {
            self.add_points(Verb::Cubic, &[x1, y1, x2, y2, x3, y3], src);
        }
    }

    fn close_path(&mut self) {
        if self.path.current.is_some() {
            self.path.current = Some(self.path.start);
            if self.geometry && self.path.verbs.last().is_some_and(|&v| v != Verb::Close) {
                self.path.verbs.push(Verb::Close);
            }
        }
    }

    fn paint(&mut self, fill: Option<FillRule>, stroke: bool, close: bool, start: usize, parts: &Parts, end: usize) {
        if close {
            self.close_path();
        }
        let source = parts.source(self.path.source.unwrap_or(start), end);
        if self.geometry && !self.path.verbs.is_empty() {
            let st = self.gs.state();
            if (fill.is_some() || stroke) && self.wants.has(Wants::PATHS) {
                self.sink.path(&PathRef { state: &st, verbs: &self.path.verbs, points: &self.path.points, fill, stroke, source });
            }
            if let Some(rule) = self.pending_clip {
                self.sink.clip(ClipChange::Path { state: &st, verbs: &self.path.verbs, points: &self.path.points, rule, source });
                self.gs.clips += 1;
            }
        }
        self.pending_clip = None;
        self.path.clear();
    }

    // Text.

    fn move_text(&mut self, x: f64, y: f64) {
        self.tlm = Matrix::translate(x, y).then(&self.tlm);
        self.tm = self.tlm;
    }

    fn end_text(&mut self, src: Source) {
        self.in_text = false;
        if self.text_clip && self.geometry {
            let st = self.gs.state();
            self.sink.clip(ClipChange::Text { state: &st, source: src });
            self.gs.clips += 1;
        }
        self.text_clip = false;
    }

    fn begin_run(&mut self) {
        self.glyphs.clear();
        self.text.clear();
    }

    /// Sets a string's glyphs from `pen` (text space, from the run's start) and moves the pen.
    fn set_string(&mut self, raw: &[u8], hex: bool, at: u32, pen: &mut (f32, f32), parts: &Parts) {
        let Some((_, font)) = self.gs.font.clone() else { return };
        let base = parts.base(at as usize);
        self.bytes.clear();
        self.offsets.clear();
        for (b, off, len) in StrBytes::new(raw, hex, at) {
            self.bytes.push(b);
            self.offsets.push((off - base, len));
        }
        let (size, h, cs, ws) = (self.gs.size, self.gs.h_scale, self.gs.char_spacing, self.gs.word_spacing);
        // The outermost marked content with replacement text gives it to its first glyph.
        let actual = self.marks.iter().position(|m| m.actual.is_some());
        let mut i = 0;
        while i < self.bytes.len() {
            let (code, len) = font.next_code(&self.bytes[i..]);
            let len = len.min(self.bytes.len() - i);
            let info = font.glyph(code, len);
            let first = self.offsets[i];
            let last = self.offsets[i + len - 1];
            let source_len = (last.0 + last.1 as u32 - first.0).min(255) as u8;
            let t0 = self.text.len() as u32;
            let how = match actual {
                Some(m) => {
                    let frame = &mut self.marks[m];
                    if !frame.used {
                        frame.used = true;
                        self.text.push_str(frame.actual.as_deref().unwrap_or(""));
                    }
                    How::ActualText
                }
                None => font.unicode(code, len, info.gid, &mut self.text),
            };
            let word = if font.is_word_space(code, len) { ws } else { 0.0 };
            let g = match info.vertical {
                Some([w1y, vx, vy]) => {
                    let g = Glyph {
                        id: info.gid,
                        x: pen.0 - vx * size * h,
                        y: pen.1 - vy * size,
                        advance: w1y * size,
                        text: (t0, self.text.len() as u32),
                        source_start: first.0,
                        source_len,
                        how,
                    };
                    pen.1 += w1y * size + cs + word;
                    g
                }
                None => {
                    let g = Glyph {
                        id: info.gid,
                        x: pen.0,
                        y: pen.1,
                        advance: info.width * size * h,
                        text: (t0, self.text.len() as u32),
                        source_start: first.0,
                        source_len,
                        how,
                    };
                    pen.0 += (info.width * size + cs + word) * h;
                    g
                }
            };
            self.glyphs.push(g);
            i += len;
        }
    }

    /// Hands the run set since [`Self::begin_run`] to the sink and moves the text matrix.
    fn end_run(&mut self, pen: (f32, f32), src: Source) {
        let Some((font, pdf_font)) = self.gs.font.clone() else {
            self.problem(ProblemKind::Resource, "text without a font", src);
            return;
        };
        self.glyph_count += self.glyphs.len() as u64;
        if self.glyph_count > MAX_GLYPHS {
            self.stop("glyphs", src);
            return;
        }
        if self.gs.render.clips() {
            self.text_clip = true;
        }
        if !self.glyphs.is_empty() {
            let mut refs = recycle(std::mem::take(&mut self.refs));
            refs.extend(self.glyphs.iter().map(|g| GlyphRef {
                id: g.id,
                x: g.x,
                y: g.y,
                advance: g.advance,
                text: &self.text[g.text.0 as usize..g.text.1 as usize],
                how: g.how,
                source_start: g.source_start,
                source_len: g.source_len,
            }));
            let st = self.gs.state();
            self.sink.text(&TextRunRef {
                state: &st,
                font,
                size: self.gs.size,
                matrix: self.tm.then(&self.gs.ctm),
                render: self.gs.render,
                char_spacing: self.gs.char_spacing,
                word_spacing: self.gs.word_spacing,
                h_scale: self.gs.h_scale,
                rise: self.gs.rise,
                vertical: pdf_font.vertical,
                glyphs: &refs,
                source: src,
            });
            self.refs = recycle(refs);
        }
        self.tm = Matrix::translate(pen.0 as f64, pen.1 as f64).then(&self.tm);
    }

    // Colour.

    fn device_colour(&mut self, stroke: bool, space: u32, values: &[f32]) {
        if !self.style {
            return;
        }
        let c = Colour::new(space, values);
        if stroke {
            self.gs.stroke = c;
            self.gs.stroke_space = None;
        } else {
            self.gs.fill = c;
            self.gs.fill_space = None;
        }
        self.bump();
    }

    fn set_space(&mut self, stroke: bool, name: &[u8], scope: &mut Scope, src: Source) {
        let device = match name {
            b"DeviceGray" | b"G" => Some((resources::DEVICE_GRAY, vec![0.0])),
            b"DeviceRGB" | b"RGB" => Some((resources::DEVICE_RGB, vec![0.0; 3])),
            b"DeviceCMYK" | b"CMYK" => Some((resources::DEVICE_CMYK, vec![0.0, 0.0, 0.0, 1.0])),
            b"Pattern" => Some((resources::PATTERN, vec![])),
            _ => None,
        };
        let (colour, space) = match device {
            Some((id, initial)) => (Colour::new(id, &initial), None),
            None => {
                let found = match scope.spaces.iter().find(|s| &*s.0 == name) {
                    Some((_, s)) => s.clone(),
                    None => {
                        let s = self.lookup(&scope.dict, b"ColorSpace", name).and_then(|(r, o)| {
                            let cs = ColourSpace::load(self.doc, &o, Some(&scope.dict)).ok()?;
                            Some((self.object_id(r), cs))
                        });
                        scope.spaces.push((name.into(), s.clone()));
                        s
                    }
                };
                match found {
                    Some((id, cs)) => (Colour::new(id, &cs.initial_colour()), Some(cs)),
                    None => {
                        self.problem(ProblemKind::Resource, "colour space", src);
                        return;
                    }
                }
            }
        };
        if stroke {
            self.gs.stroke = colour;
            self.gs.stroke_space = space;
        } else {
            self.gs.fill = colour;
            self.gs.fill_space = space;
        }
        self.bump();
    }

    fn set_colour(&mut self, stroke: bool, a: &[Operand<'_>], scope: &mut Scope, src: Source) {
        let (pattern, numbers) = match a.split_last() {
            Some((Operand::Name(n), rest)) => (Some(lexer::name(n).into_owned()), rest),
            _ => (None, a),
        };
        let values: Vec<f32> = numbers.iter().filter_map(num).collect();
        if values.len() != numbers.len() {
            self.problem(ProblemKind::Operands, "sc", src);
            return;
        }
        let pattern = match pattern {
            Some(n) => match self.lookup(&scope.dict, b"Pattern", &n) {
                Some((r, _)) => Some(self.object_id(r)),
                None => {
                    self.problem(ProblemKind::Resource, "pattern", src);
                    return;
                }
            },
            None => None,
        };
        let target = if stroke { &mut self.gs.stroke } else { &mut self.gs.fill };
        let space = if stroke { &self.gs.stroke_space } else { &self.gs.fill_space };
        // The space's component count when known: extra operands are dropped from the front.
        let n = space.as_ref().map_or(values.len(), |s| if pattern.is_some() { values.len() } else { s.components() });
        let take = &values[values.len().saturating_sub(n)..];
        let mut c = Colour::new(target.space, take);
        c.pattern = pattern;
        *target = c;
        self.bump();
    }

    // XObjects.

    fn xobject(&mut self, name: &[u8], scope: &mut Scope, src: Source) {
        let Some((r, Object::Stream(s))) = self.lookup(&scope.dict, b"XObject", name) else {
            self.problem(ProblemKind::Resource, "XObject", src);
            return;
        };
        match s.dict.get_name(b"Subtype") {
            Some(b"Form") => self.form(r, &s, scope, src),
            Some(b"Image") if self.wants.has(Wants::IMAGES) => {
                let id = self.object_id(r);
                let flag = |k: &[u8]| s.dict.get(k).and_then(Object::as_bool).unwrap_or(false);
                let st = self.gs.state();
                self.sink.image(&ImageRef {
                    state: &st,
                    data: ImageDataRef::Resource(id),
                    stencil: flag(b"ImageMask"),
                    interpolate: flag(b"Interpolate"),
                    source: src,
                });
            }
            // Images nobody wants; PostScript XObjects paint nothing.
            _ => {}
        }
    }

    fn form(&mut self, r: Option<Ref>, s: &Stream, scope: &Scope, src: Source) {
        if self.forms.len() >= MAX_FORMS || r.is_some_and(|r| self.forms.contains(&r)) {
            self.problem(ProblemKind::Recursion, "a form inside itself", src);
            return;
        }
        let doc = self.doc;
        let d = &s.dict;
        let matrix = d.get(b"Matrix").and_then(|m| doc.resolve(m).ok()).and_then(|m| matrix_of(doc, &m)).unwrap_or(Matrix::IDENTITY);
        let bbox = d.get(b"BBox").and_then(|b| doc.resolve(b).ok()).and_then(|b| {
            let a = b.as_array()?;
            let v: Vec<f32> = a.iter().filter_map(|o| doc.resolve(o).ok()?.as_f64().map(|v| v as f32)).collect();
            <[f32; 4]>::try_from(v).ok().map(|[x0, y0, x1, y1]| [x0.min(x1), y0.min(y1), x0.max(x1), y0.max(y1)])
        });
        let group =
            d.get(b"Group").and_then(|g| doc.resolve_dict(g).ok().flatten()).filter(|g| g.get_name(b"S") == Some(b"Transparency")).map(
                |g| GroupAttrs {
                    isolated: g.get(b"I").and_then(Object::as_bool).unwrap_or(false),
                    knockout: g.get(b"K").and_then(Object::as_bool).unwrap_or(false),
                    space: g.get(b"CS").map(|cs| match cs {
                        Object::Name(n) => match n.as_bytes() {
                            b"DeviceGray" => resources::DEVICE_GRAY,
                            b"DeviceCMYK" => resources::DEVICE_CMYK,
                            _ => resources::DEVICE_RGB,
                        },
                        o => self.object_id(o.as_ref()),
                    }),
                },
            );
        let own_res = d.get(b"Resources").and_then(|o| doc.resolve_dict(o).ok().flatten());
        let object = self.object_id(r) as u64;
        let mut h = DefaultHasher::new();
        // A form without resources reads its parent's: the parent is part of what it is.
        (object, self.gs.inherited(), own_res.is_none().then_some(scope.serial)).hash(&mut h);
        let key = h.finish();

        // The decoded stream, once per page.
        let cached = r.and_then(|r| self.form_data.get(&r).cloned());
        let (data, stream) = match cached {
            Some(c) => c,
            None => match doc.decode_stream(s) {
                Ok(dec) => {
                    let stream = self.sink.stream(dovo_page::model::SourceStream { kind: dovo_page::model::SourceKind::Form, id: object });
                    let c: (Rc<[u8]>, u32) = (dec.data.into(), stream);
                    if let Some(r) = r {
                        self.form_data.insert(r, c.clone());
                    }
                    c
                }
                Err(_) => {
                    self.problem(ProblemKind::Stream, "a form's stream", src);
                    return;
                }
            },
        };

        let st = self.gs.state();
        let place = PlaceRef { state: &st, kind: PlacedKind::Form, key, object, matrix, bbox, group, source: src };
        if self.sink.reuse(&place) {
            return;
        }
        self.sink.group(GroupEdge::Begin(&place));

        let mut inner = match own_res {
            Some(res) => self.scope(res),
            None => Scope { dict: scope.dict.clone(), serial: scope.serial, fonts: Vec::new(), spaces: Vec::new() },
        };
        // The form's list is in its own space; its state starts as the caller's.
        let (tm, tlm, in_text, text_clip) = (self.tm, self.tlm, self.in_text, self.text_clip);
        let path = std::mem::take(&mut self.path);
        let pending = self.pending_clip.take();
        let compat = std::mem::take(&mut self.compat);
        let lost = std::mem::take(&mut self.lost_saves);
        self.in_text = false;
        self.saved.push(self.gs.clone());
        let (saves, marks) = (self.saved.len(), self.marks.len());
        self.gs.ctm = Matrix::IDENTITY;
        self.gs.clips = 0;
        self.bump();
        if let Some(r) = r {
            self.forms.push(r);
        }

        self.run(&data, &Parts::new(vec![(0, stream)]), &mut inner);

        if r.is_some() {
            self.forms.pop();
        }
        let end = Source { stream, start: data.len() as u32, end: data.len() as u32 };
        self.unwind(saves, marks, end);
        self.restore();
        (self.tm, self.tlm, self.in_text, self.text_clip) = (tm, tlm, in_text, text_clip);
        self.path = path;
        self.pending_clip = pending;
        self.compat = compat;
        self.lost_saves = lost;
        self.sink.group(GroupEdge::End);
    }

    // Marked content.

    fn begin_marked(&mut self, tag: &[u8], props: Option<Operand<'_>>, scope: &mut Scope) {
        let (dict, id) = match props {
            Some(Operand::Dict { raw, .. }) => (Parser::new(raw).object().ok().and_then(|o| o.as_dict().cloned()), None),
            Some(Operand::Name(n)) => match self.lookup(&scope.dict, b"Properties", &lexer::name(n)) {
                Some((r, Object::Dict(d))) => {
                    let id = self.structure().then(|| self.object_id(r));
                    (Some(d), id)
                }
                _ => (None, None),
            },
            _ => (None, None),
        };
        let actual = dict
            .as_ref()
            .and_then(|d| d.get(b"ActualText"))
            .and_then(|o| self.doc.resolve(o).ok())
            .and_then(|o| o.as_string().map(crate::text::decode));
        if self.structure() {
            let mcid = dict.as_ref().and_then(|d| d.get_int(b"MCID")).map(|m| m as i32);
            self.sink.marked(MarkedEdge::Begin { tag, mcid, actual_text: actual.as_deref(), properties: id });
        }
        self.marks.push(MarkFrame { actual, used: false });
    }

    fn end_marked(&mut self) {
        self.marks.pop();
        if self.structure() {
            self.sink.marked(MarkedEdge::End);
        }
    }

    fn structure(&self) -> bool {
        self.wants.has(Wants::STRUCTURE)
    }
}

fn dash_array(raw: &[u8]) -> Vec<f32> {
    let mut lx = OpLexer::new(raw);
    let mut out = Vec::new();
    while let Some((Token::Operand(Operand::Number(n)), _)) = lx.next() {
        out.push(n as f32);
    }
    out
}

fn intent(name: &[u8]) -> u8 {
    match name {
        b"AbsoluteColorimetric" => 1,
        b"Perceptual" => 2,
        b"Saturation" => 3,
        _ => 0,
    }
}

fn blend(name: &[u8]) -> Option<Blend> {
    Some(match name {
        b"Normal" | b"Compatible" => Blend::Normal,
        b"Multiply" => Blend::Multiply,
        b"Screen" => Blend::Screen,
        b"Overlay" => Blend::Overlay,
        b"Darken" => Blend::Darken,
        b"Lighten" => Blend::Lighten,
        b"ColorDodge" => Blend::ColorDodge,
        b"ColorBurn" => Blend::ColorBurn,
        b"HardLight" => Blend::HardLight,
        b"SoftLight" => Blend::SoftLight,
        b"Difference" => Blend::Difference,
        b"Exclusion" => Blend::Exclusion,
        b"Hue" => Blend::Hue,
        b"Saturation" => Blend::Saturation,
        b"Color" => Blend::Color,
        b"Luminosity" => Blend::Luminosity,
        _ => return None,
    })
}

fn matrix_of(doc: &Document, o: &Object) -> Option<Matrix> {
    let a = o.as_array()?;
    let v: Vec<f64> = a.iter().filter_map(|o| doc.resolve(o).ok()?.as_f64()).collect();
    let [a, b, c, d, e, f] = <[f64; 6]>::try_from(v).ok()?;
    Some(Matrix::new(a, b, c, d, e, f))
}

/// An inline image's parameters as key and value pairs.
fn inline_params(params: &[u8]) -> Vec<(Vec<u8>, Object)> {
    let mut p = Parser::new(params);
    let mut out = Vec::new();
    for _ in 0..64 {
        let Ok(Object::Name(k)) = p.object() else { break };
        let Ok(v) = p.object() else { break };
        out.push((k.as_bytes().to_vec(), v));
    }
    out
}

fn inline_flag(params: &[u8], keys: &[&[u8]]) -> bool {
    inline_params(params).iter().any(|(k, v)| keys.contains(&k.as_slice()) && v.as_bool() == Some(true))
}

/// The length of an unfiltered inline image's data, when its parameters give it.
fn inline_length(params: &[u8]) -> Option<usize> {
    let p = inline_params(params);
    let get = |keys: [&[u8]; 2]| p.iter().find(|(k, _)| keys.contains(&k.as_slice())).map(|(_, v)| v);
    if get([b"F", b"Filter"]).is_some_and(|f| !matches!(f, Object::Array(a) if a.is_empty())) {
        return None;
    }
    let w = get([b"W", b"Width"])?.as_int()?;
    let h = get([b"H", b"Height"])?.as_int()?;
    let mask = get([b"IM", b"ImageMask"]).and_then(Object::as_bool).unwrap_or(false);
    let (comps, bpc) = if mask {
        (1, 1)
    } else {
        let comps = match get([b"CS", b"ColorSpace"])? {
            Object::Name(n) => match n.as_bytes() {
                b"G" | b"DeviceGray" | b"CalGray" | b"I" | b"Indexed" => 1,
                b"RGB" | b"DeviceRGB" | b"CalRGB" => 3,
                b"CMYK" | b"DeviceCMYK" => 4,
                _ => return None,
            },
            Object::Array(a) if matches!(a.first().and_then(Object::as_name), Some(b"I" | b"Indexed")) => 1,
            _ => return None,
        };
        (comps, get([b"BPC", b"BitsPerComponent"])?.as_int()?)
    };
    if !(1..=1 << 16).contains(&w) || !(1..=1 << 16).contains(&h) || !matches!(bpc, 1 | 2 | 4 | 8 | 16) {
        return None;
    }
    let row = (w as usize * comps * bpc as usize).div_ceil(8);
    row.checked_mul(h as usize)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn inline_lengths() {
        assert_eq!(inline_length(b"/W 4 /H 2 /BPC 8 /CS /RGB"), Some(24));
        assert_eq!(inline_length(b"/W 9 /H 2 /IM true"), Some(4));
        assert_eq!(inline_length(b"/Width 3 /Height 1 /BitsPerComponent 4 /ColorSpace [/I /RGB 1 <000000FFFFFF>]"), Some(2));
        assert_eq!(inline_length(b"/W 4 /H 2 /BPC 8 /CS /RGB /F /Fl"), None);
        assert_eq!(inline_length(b"/W 4 /H 2 /BPC 8 /CS /CS0"), None);
        assert!(inline_flag(b"/IM true /W 1", &[b"IM"]) && !inline_flag(b"/W 1", &[b"IM"]));
    }

    #[test]
    fn parts_map_sources() {
        let p = Parts::new(vec![(0, 3), (10, 4)]);
        assert_eq!(p.source(2, 6), Source { stream: 3, start: 2, end: 6 });
        // A range running into the next part is cut at its end.
        assert_eq!(p.source(8, 14), Source { stream: 3, start: 8, end: 10 });
        assert_eq!(p.source(12, 14), Source { stream: 4, start: 2, end: 4 });
        assert_eq!(p.base(12), 10);
    }
}
