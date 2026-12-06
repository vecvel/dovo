//! Kerning from `kerx`, the extended kerning table (TrueType Reference Manual, chapter 6), and
//! from `kern` under either header: the OpenType one (version 0, 16-bit lengths) and Apple's
//! (version 1.0, 32-bit lengths). Both tables are lists of subtables:
//!
//! - pair lists (`kerx` and `kern` format 0) and class tables (`kerx` format 2, the old class
//!   tables of `kern` format 2, the indexed classes of `kern` format 3, the 2D index table of
//!   `kerx` format 6), applied between each glyph and the next one that is not a mark: the
//!   value splits between the left glyph's advance and the right glyph's advance and offset;
//! - state machines (`kerx`/`kern` format 1) that push glyphs and then add a list of values to
//!   the pushed glyphs, and `kerx` format 4, which attaches a glyph to a marked one by control
//!   points, `ankr` anchors or coordinates.
//!
//! Cross-stream subtables move glyphs across the line instead; the first one chains every glyph
//! to the one before it (in logical order), so a vertical shift carries on to the glyphs after.

use super::super::buffer::{Attach, Buffer, GlyphPos};
use super::super::layout::{i16_, u16_, u32_};
use super::super::buffer::flag;
use super::compiled::{BUDGET, Collected, Entries, GlyphIndex, Values};
use super::lookup::Lookup;
use super::state::{CompiledTable, Entry, Fast, Machine, RangeFlags, Run, StateTable, drive};
use crate::font::Font;

const MAX_SUBTABLES: usize = 1024;
/// Marks a cross-stream chain link to no glyph (a run's first glyph): the glyph counts as
/// attached, but nothing moves it.
const NO_GLYPH: u32 = u32::MAX;
/// A cross-stream value that ends the glyph's attachment and puts it back on the line.
const RESET_CROSS: i32 = -0x8000;

#[derive(Clone, Copy, Debug)]
enum Format<'a> {
    /// Sorted (left, right, value) records.
    Pairs(&'a [u8]),
    /// `kerx` format 2: class lookups give byte offsets of a row and a column in a value array.
    Classes { left: Lookup<'a>, right: Lookup<'a>, array: usize },
    /// `kern` format 2: the same with class arrays (first glyph, count, offsets).
    OldClasses { left: usize, right: usize, array: usize },
    /// `kern` format 3: byte classes per glyph and a byte index per class pair. `values` is
    /// where the value array starts.
    Indexed { glyphs: usize, values: usize, count: usize, left: usize, right: usize },
    /// `kerx` format 6: row and column lookups (32-bit when `long`) that sum to a value index.
    Table { long: bool, rows: Lookup<'a>, columns: Lookup<'a>, array: usize, vector: usize },
    /// Format 1: a state machine that pushes glyphs and kerns them from an action list.
    Contextual { st: StateTable<'a>, actions: usize },
    /// `kerx` format 4: a state machine that attaches glyphs to a marked glyph; `action` is the
    /// action type, `data` where the action records start in the state table's data.
    Anchors { st: StateTable<'a>, action: u32, data: usize },
    Other,
}

/// A subtable's compiled lookups.
#[derive(Clone, Debug)]
enum Compiled {
    /// A state machine.
    Machine(CompiledTable),
    /// A pair list.
    Pairs(PairList),
    /// Format 2: the left and right classes (row and column offsets).
    Offsets(Values<u16>, Values<u16>),
    /// Format 6: the row and column indices.
    Indices(Values<u32>, Values<u32>),
}

/// A sorted pair list by left glyph number: the right glyphs and values of each left glyph's
/// pairs.
#[derive(Clone, Debug)]
struct PairList {
    /// Where each number's pairs start (and the last one's end).
    starts: Box<[u32]>,
    rights: Box<[u16]>,
    values: Box<[i16]>,
}

impl PairList {
    /// The pairs over `index`; `None` unless they are sorted without repeats (when the font's
    /// own search finds every pair).
    fn new(pairs: &[u8], index: &GlyphIndex) -> Option<PairList> {
        let records = pairs.as_chunks::<6>().0;
        let key = |p: &[u8; 6]| u32::from_be_bytes([p[0], p[1], p[2], p[3]]);
        if records.windows(2).any(|w| key(&w[0]) >= key(&w[1])) {
            return None;
        }
        let mut starts = vec![0u32; index.len() + 1].into_boxed_slice();
        let numbered = |p: &[u8; 6]| index.get(u16::from_be_bytes([p[0], p[1]]));
        records.iter().filter_map(numbered).for_each(|k| starts[k + 1] += 1);
        for k in 1..starts.len() {
            starts[k] += starts[k - 1];
        }
        let rights = records.iter().filter(|p| numbered(p).is_some()).map(|p| u16::from_be_bytes([p[2], p[3]])).collect();
        let values = records.iter().filter(|p| numbered(p).is_some()).map(|p| i16::from_be_bytes([p[4], p[5]])).collect();
        Some(PairList { starts, rights, values })
    }

    fn cost(pairs: usize, numbers: usize) -> usize {
        pairs * 4 + (numbers + 1) * 4
    }

    fn range(&self, k: usize) -> std::ops::Range<usize> {
        self.starts[k] as usize..self.starts[k + 1] as usize
    }

    /// The value of the pair of left glyph number `k` and `right`.
    fn get(&self, k: usize, right: u16) -> Option<i16> {
        let range = self.range(k);
        let at = self.rights[range.clone()].binary_search(&right).ok()?;
        Some(self.values[range.start + at])
    }
}

#[derive(Clone, Debug)]
struct Subtable<'a> {
    /// The subtable from its start (to the table's end for the last one).
    data: &'a [u8],
    horizontal: bool,
    cross: bool,
    backwards: bool,
    /// Variation subtables of Apple `kern` (not applied).
    variation: bool,
    tuples: u32,
    format: Format<'a>,
    compiled: Option<Compiled>,
}

impl Subtable<'_> {
    fn is_machine(&self) -> bool {
        matches!(self.format, Format::Contextual { .. } | Format::Anchors { .. })
    }
}

/// A parsed `kerx` or `kern` table.
#[derive(Clone, Debug)]
pub(in crate::shape) struct Kerning<'a> {
    /// `kerx` (32-bit state tables and offsets) or `kern`.
    extended: bool,
    subtables: Vec<Subtable<'a>>,
    ankr: Option<&'a [u8]>,
    /// The glyphs the compiled lookups list.
    index: GlyphIndex,
}

/// Which `kern` header a subtable has.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Header {
    Kerx,
    OpenType,
    Apple,
}

impl<'a> Kerning<'a> {
    /// `kerx`, `None` when it is damaged (then the font has none).
    pub fn kerx(data: &'a [u8], ankr: Option<&'a [u8]>, num_glyphs: u16) -> Option<Kerning<'a>> {
        if u16_(data, 0)? < 2 {
            return None;
        }
        let n = u32_(data, 4)? as usize;
        let subtables = Self::subtables(data, 8, n, Header::Kerx)?;
        if u16_(data, 0)? >= 3 {
            // Glyph coverage bitmaps follow the subtables: one offset per subtable.
            let at = subtables.last().map_or(8, |s| data.len() - s.data.len() + u32_(s.data, 0).unwrap_or(0) as usize);
            for i in 0..n {
                let off = u32_(data, at + i * 4)?;
                if off != u32::MAX {
                    let start = at.checked_add(off as usize)?;
                    data.get(start..start.checked_add(num_glyphs.div_ceil(8) as usize)?)?;
                }
            }
        }
        Some(Kerning { extended: true, subtables, ankr: ankr.filter(|a| u16_(a, 0) == Some(0)), index: GlyphIndex::default() })
    }

    /// `kern` in either header, `None` when it is damaged or has no subtables.
    pub fn kern(data: &'a [u8]) -> Option<Kerning<'a>> {
        let subtables = match u16_(data, 0)? {
            0 => Self::subtables(data, 4, u16_(data, 2)? as usize, Header::OpenType)?,
            1 => Self::subtables(data, 8, u32_(data, 4)? as usize, Header::Apple)?,
            _ => return None,
        };
        if subtables.is_empty() {
            return None;
        }
        Some(Kerning { extended: false, subtables, ankr: None, index: GlyphIndex::default() })
    }

    fn subtables(data: &'a [u8], mut at: usize, n: usize, header: Header) -> Option<Vec<Subtable<'a>>> {
        if n > MAX_SUBTABLES {
            return None;
        }
        let mut out = Vec::with_capacity(n);
        for i in 0..n {
            let (len, head, coverage, format, tuples) = match header {
                Header::Kerx => {
                    let c = u32_(data, at + 4)?;
                    (u32_(data, at)? as usize, 12, c, c & 0xFF, u32_(data, at + 8)?)
                }
                Header::OpenType => (u16_(data, at + 2)? as usize, 6, *data.get(at + 5)? as u32, *data.get(at + 4)? as u32, 0),
                Header::Apple => (u32_(data, at)? as usize, 8, *data.get(at + 4)? as u32, *data.get(at + 5)? as u32, 0),
            };
            let end = at.checked_add(len)?;
            if len < head || end > data.len() {
                return None;
            }
            // Only the last subtable may read past its length (old `kern` tables overflow it).
            let sub = if i + 1 < n { &data[at..end] } else { &data[at..] };
            let (horizontal, cross, backwards, variation) = match header {
                Header::Kerx => (coverage & 0x8000_0000 == 0, coverage & 0x4000_0000 != 0, coverage & 0x1000_0000 != 0, false),
                Header::OpenType => (coverage & 1 != 0, coverage & 4 != 0, false, false),
                Header::Apple => (coverage & 0x80 == 0, coverage & 0x40 != 0, false, coverage & 0x20 != 0),
            };
            let format = Self::format(sub, head, format, header)?;
            out.push(Subtable { data: sub, horizontal, cross, backwards, variation, tuples, format, compiled: None });
            at = end;
        }
        Some(out)
    }

    fn format(sub: &'a [u8], head: usize, format: u32, header: Header) -> Option<Format<'a>> {
        let kerx = header == Header::Kerx;
        let field = |i: usize| if kerx { u32_(sub, head + i * 4).map(|v| v as usize) } else { u16_(sub, head + i * 2).map(|v| v as usize) };
        let within = |off: usize| (off <= sub.len()).then_some(off);
        Some(match format {
            0 => {
                let n = field(0)?;
                let start = head + if kerx { 16 } else { 8 };
                Format::Pairs(sub.get(start..start.checked_add(n.checked_mul(6)?)?)?)
            }
            1 => {
                let machine = &sub[head..];
                let st = if kerx { StateTable::extended(machine, 2)? } else { StateTable::original(machine, 0)? };
                let actions = if kerx { u32_(machine, 16)? as usize } else { u16_(machine, 8)? as usize };
                Format::Contextual { st, actions }
            }
            2 if kerx => {
                let (left, right, array) = (within(field(1)?)?, within(field(2)?)?, within(field(3)?)?);
                Format::Classes { left: Lookup::new(&sub[left..], 2), right: Lookup::new(&sub[right..], 2), array }
            }
            2 => {
                let (left, right, array) = (field(1)?, field(2)?, within(field(3)?)?);
                for t in [left, right] {
                    let count = u16_(sub, t + 2)? as usize;
                    sub.get(t + 4..t + 4 + count * 2)?;
                }
                Format::OldClasses { left, right, array }
            }
            3 if !kerx => {
                let glyphs = u16_(sub, head)? as usize;
                let values = *sub.get(head + 2)? as usize;
                let (left, right) = (*sub.get(head + 3)? as usize, *sub.get(head + 4)? as usize);
                sub.get(head + 6..head + 6 + values * 2 + glyphs * 2 + left * right)?;
                Format::Indexed { glyphs, values: head + 6, count: values, left, right }
            }
            4 if kerx => {
                // The action type and the offset, from the state table, of the action data.
                let machine = &sub[head..];
                let flags = u32_(machine, 16)?;
                Format::Anchors { st: StateTable::extended(machine, 2)?, action: flags >> 30, data: (flags & 0x00FF_FFFF) as usize }
            }
            6 if kerx => {
                let flags = u32_(sub, head)?;
                let long = flags & 1 != 0;
                let off = |i: usize| u32_(sub, head + 8 + i * 4).map(|v| v as usize).and_then(within);
                let (rows, columns, array, vector) = (off(0)?, off(1)?, off(2)?, off(3)?);
                let size = if long { 4 } else { 2 };
                Format::Table { long, rows: Lookup::new(&sub[rows..], size), columns: Lookup::new(&sub[columns..], size), array, vector }
            }
            _ => Format::Other,
        })
    }

    /// Compiles the lookups of the subtables that apply (all but machines and cross-stream ones
    /// `with_gpos`), within the budget.
    pub fn compile(&mut self, with_gpos: bool, num_glyphs: u16) {
        let mut entries = Vec::with_capacity(self.subtables.len() * 2);
        for sub in &self.subtables {
            let (a, b) = if sub.skipped(with_gpos) { (None, None) } else { sub.lookups(num_glyphs) };
            entries.push(a);
            entries.push(b);
        }
        let collected = Collected::new(entries, num_glyphs);
        let index = &collected.index;
        let mut budget = BUDGET.saturating_sub(index.bytes());
        let n = index.len();
        let extended = self.extended;
        for (sub, pair) in self.subtables.iter_mut().zip(collected.entries.chunks(2)) {
            let (Some(a), b) = (&pair[0], pair[1].as_deref()) else { continue };
            let lookups = |e: &[(u16, u32)]| Values::new(index, e, 0u16, |v| (v as u16, true));
            let indices = |e: &[(u16, u32)]| Values::new(index, e, 0u32, |v| (v, true));
            sub.compiled = match (sub.format, b) {
                (Format::Pairs(pairs), _) if Collected::afford(&mut budget, PairList::cost(pairs.len() / 6, n)) => PairList::new(pairs, index).map(Compiled::Pairs),
                (Format::Classes { .. }, Some(b)) if Collected::afford(&mut budget, 2 * Values::<u16>::cost(n)) => {
                    Some(Compiled::Offsets(lookups(a), lookups(b)))
                }
                (Format::Table { .. }, Some(b)) if Collected::afford(&mut budget, 2 * Values::<u32>::cost(n)) => {
                    Some(Compiled::Indices(indices(a), indices(b)))
                }
                (format @ (Format::Contextual { st, .. } | Format::Anchors { st, .. }), _) => {
                    st.compile(index, a, |e| acts(format, e, extended), |e| actionable(format, e, extended), &mut budget).map(Compiled::Machine)
                }
                _ => None,
            };
        }
        self.index = collected.index;
    }

    /// Whether a subtable kerns with a state machine (format 1).
    pub fn has_state_machine(&self) -> bool {
        self.subtables.iter().any(|s| matches!(s.format, Format::Contextual { .. }))
    }

    pub fn has_cross_stream(&self) -> bool {
        self.subtables.iter().any(|s| s.cross)
    }

    /// Kerns the run (logical order, positions set). With GPOS applied too, only the in-line
    /// pair subtables run.
    #[allow(clippy::too_many_arguments)]
    pub fn apply(&self, font: &Font, coords: &[i16], buf: &mut Buffer, kern_mask: u32, rtl: bool, with_gpos: bool) {
        let num_glyphs = font.num_glyphs();
        let mut ops = (buf.len() as u64 * 64).max(16384);
        let mut reversed = false;
        let mut chained = false;
        for sub in &self.subtables {
            if sub.skipped(with_gpos) {
                continue;
            }
            if !sub.may_apply(buf, &self.index, num_glyphs, self.extended) {
                continue;
            }
            if sub.cross && !chained {
                chained = true;
                // Links run in logical order, whichever way the buffer is turned now.
                let n = buf.len();
                for (i, p) in buf.pos.iter_mut().enumerate() {
                    let at = if reversed { n - 1 - i } else { i };
                    let parent = if rtl { at + 1 } else { at.wrapping_sub(1) };
                    p.attach = Attach::Cursive(if parent < n { parent as u32 } else { NO_GLYPH });
                }
            }
            let reverse = sub.backwards != rtl;
            if reverse != reversed {
                buf.info.reverse();
                buf.pos.reverse();
                reversed = reverse;
            }
            let cx = Cx { font, coords, sub, kern_mask, reversed, ankr: self.ankr, num_glyphs, index: &self.index };
            match sub.format {
                Format::Contextual { st, actions } => {
                    if kern_mask == 0 && !sub.cross {
                        continue;
                    }
                    let mut m = Contextual { cx: &cx, extended: self.extended, st, actions, stack: [0; 8], depth: 0, top: 0 };
                    let mut run = Run { buf: &mut *buf, idx: 0, ops: &mut ops, num_glyphs, seen: None };
                    drive(&st, sub.fast(&self.index), &mut run, &[EVERYWHERE], 1, &mut m);
                }
                Format::Anchors { st, .. } => {
                    let mut m = Anchors { cx: &cx, mark: None };
                    let mut run = Run { buf: &mut *buf, idx: 0, ops: &mut ops, num_glyphs, seen: None };
                    drive(&st, sub.fast(&self.index), &mut run, &[EVERYWHERE], 1, &mut m);
                }
                Format::Other => {}
                _ => {
                    if kern_mask != 0 && !sub.backwards {
                        kern_pairs(buf, &cx);
                    }
                }
            }
        }
        if reversed {
            buf.info.reverse();
            buf.pos.reverse();
        }
    }
}

const EVERYWHERE: RangeFlags = RangeFlags { flags: 1, first: 0, last: u32::MAX };

/// What a subtable's actions need.
struct Cx<'c, 'a> {
    font: &'c Font<'a>,
    coords: &'c [i16],
    sub: &'c Subtable<'a>,
    kern_mask: u32,
    /// The buffer is in reverse logical order.
    reversed: bool,
    ankr: Option<&'a [u8]>,
    num_glyphs: u16,
    index: &'c GlyphIndex,
}

/// A compiled lookup's value for `glyph`, or the lookup's own when the glyph has no number.
#[inline(always)]
fn value<T: Copy + Into<u32>>(map: &Values<T>, index: &GlyphIndex, lookup: &Lookup, glyph: u16, num_glyphs: u16) -> Option<u32> {
    match index.get(glyph) {
        Some(k) => map.marked(k).then(|| map.value(k).into()),
        None => lookup.get(glyph, num_glyphs),
    }
}

impl Cx<'_, '_> {
    fn logical(&self, i: usize, len: usize) -> u32 {
        (if self.reversed { len - 1 - i } else { i }) as u32
    }

    /// A pair or table value; with tuples, the value is the offset (from `base`) of a value per
    /// tuple, and the first one applies.
    fn tuple(&self, value: i32, base: usize) -> i32 {
        if self.sub.tuples == 0 {
            return value;
        }
        base.checked_add(value as u32 as usize)
            .filter(|_| value >= 0)
            .and_then(|at| {
                self.sub.data.get(at..at.checked_add(self.sub.tuples as usize * 2)?)?;
                i16_(self.sub.data, at)
            })
            .map_or(0, |v| v as i32)
    }

    /// The kerning between `left` and `right` of a pair subtable.
    fn pair(&self, left: u16, right: u16) -> i32 {
        let d = self.sub.data;
        let ng = self.num_glyphs;
        match self.sub.format {
            Format::Pairs(pairs) => {
                if let (Some(Compiled::Pairs(list)), Some(k)) = (&self.sub.compiled, self.index.get(left)) {
                    return list.get(k, right).map_or(0, |v| self.tuple(v as i32, 0));
                }
                let key = (left as u32) << 16 | right as u32;
                let (mut lo, mut hi) = (0usize, pairs.len() / 6);
                while lo < hi {
                    let mid = (lo + hi) / 2;
                    let k = u32_(pairs, mid * 6).unwrap_or(0);
                    match k.cmp(&key) {
                        std::cmp::Ordering::Less => lo = mid + 1,
                        std::cmp::Ordering::Greater => hi = mid,
                        std::cmp::Ordering::Equal => return self.tuple(i16_(pairs, mid * 6 + 4).unwrap_or(0) as i32, 0),
                    }
                }
                0
            }
            Format::Classes { left: lc, right: rc, array } => {
                let (l, r) = match &self.sub.compiled {
                    Some(Compiled::Offsets(lm, rm)) => (value(lm, self.index, &lc, left, ng), value(rm, self.index, &rc, right, ng)),
                    _ => (lc.get(left, ng), rc.get(right, ng)),
                };
                let (Some(l), Some(r)) = (l, r) else { return 0 };
                let at = array + (l as usize + r as usize) / 2 * 2;
                i16_(d, at).map_or(0, |v| self.tuple(v as i32, 0))
            }
            Format::OldClasses { left: lt, right: rt, array } => {
                let class = |t: usize, g: u16| {
                    let i = g.wrapping_sub(u16_(d, t)?) as usize;
                    (i < u16_(d, t + 2)? as usize).then(|| u16_(d, t + 4 + i * 2)).flatten().filter(|&c| c != 1)
                };
                let (Some(l), Some(r)) = (class(lt, left), class(rt, right)) else { return 0 };
                let Some(rel) = (l as usize + r as usize).checked_sub(array) else { return 0 };
                i16_(d, array + rel / 2 * 2).map_or(0, |v| v as i32)
            }
            Format::Indexed { glyphs, values: values_at, count: values, left: lcount, right: rcount } => {
                let left_at = values_at + values * 2;
                let right_at = left_at + glyphs;
                let index_at = right_at + glyphs;
                let class = |at: usize, g: u16| if (g as usize) < glyphs { d.get(at + g as usize).copied().unwrap_or(0) } else { 0 } as usize;
                let (l, r) = (class(left_at, left), class(right_at, right));
                if l >= lcount || r >= rcount {
                    return 0;
                }
                let Some(&k) = d.get(index_at + l * rcount + r) else { return 0 };
                if k as usize >= values {
                    return 0;
                }
                i16_(d, values_at + k as usize * 2).map_or(0, |v| v as i32)
            }
            Format::Table { long, rows, columns, array, vector } => {
                let (l, r) = match &self.sub.compiled {
                    Some(Compiled::Indices(rm, cm)) => (value(rm, self.index, &rows, left, ng), value(cm, self.index, &columns, right, ng)),
                    _ => (rows.get(left, ng), columns.get(right, ng)),
                };
                let (Some(l), Some(r)) = (l, r) else { return 0 };
                let Some(offset) = l.checked_add(r) else { return 0 };
                let v = if long {
                    (offset as usize).checked_mul(4).and_then(|o| u32_(d, array.checked_add(o)?)).map(|v| v as i32)
                } else {
                    i16_(d, array + offset as usize * 2).map(|v| v as i32)
                };
                v.map_or(0, |v| self.tuple(v, vector))
            }
            _ => 0,
        }
    }
}

/// Whether an entry of the start state starts a machine's work (besides leaving the state).
fn acts(format: Format, e: &Entry, extended: bool) -> bool {
    match format {
        Format::Contextual { .. } => e.flags & PUSH != 0 || Contextual::acts(e, extended),
        Format::Anchors { .. } => e.flags & MARK != 0 || e.u16(0) != 0xFFFF,
        _ => false,
    }
}

/// Whether an entry changes positions (in any state of the machine).
fn actionable(format: Format, e: &Entry, extended: bool) -> bool {
    match format {
        Format::Contextual { .. } => Contextual::acts(e, extended),
        Format::Anchors { .. } => e.u16(0) != 0xFFFF,
        _ => false,
    }
}

impl<'a> Subtable<'a> {
    /// Subtables `apply` passes over.
    fn skipped(&self, with_gpos: bool) -> bool {
        (with_gpos && (self.is_machine() || self.cross)) || self.variation || !self.horizontal
    }

    /// The entries of the lookups to compile: a machine's classes, a pair list's left glyphs,
    /// the left and right lookups of the class formats.
    fn lookups(&self, num_glyphs: u16) -> (Option<Entries>, Option<Entries>) {
        match self.format {
            Format::Pairs(pairs) => {
                let mut left: Entries = pairs.as_chunks::<6>().0.iter().map(|p| (u16::from_be_bytes([p[0], p[1]]), 0)).collect();
                left.dedup();
                (Some(left), None)
            }
            Format::Classes { left, right, .. } => (left.entries(num_glyphs), right.entries(num_glyphs)),
            Format::Table { rows, columns, .. } => (rows.entries(num_glyphs), columns.entries(num_glyphs)),
            Format::Contextual { st, .. } | Format::Anchors { st, .. } => (st.class_lookup().and_then(|l| l.entries(num_glyphs)), None),
            _ => (None, None),
        }
    }

    fn fast<'c>(&'c self, index: &'c GlyphIndex) -> Option<Fast<'c>> {
        match &self.compiled {
            Some(Compiled::Machine(table)) => Some(Fast { index, table }),
            _ => None,
        }
    }

    /// Whether some glyph of the run can start the subtable's work.
    fn may_apply(&self, buf: &Buffer, index: &GlyphIndex, num_glyphs: u16, extended: bool) -> bool {
        let glyphs = || buf.info.iter().map(|g| g.glyph);
        let d = self.data;
        let format = self.format;
        let acts = move |e: &Entry| acts(format, e, extended);
        if let Some(c) = &self.compiled {
            let marked = |map_marked: &dyn Fn(usize) -> bool, slow: &dyn Fn(u16) -> bool| glyphs().any(|g| index.get(g).map_or_else(|| slow(g), map_marked));
            return match (c, format) {
                (Compiled::Machine(_), Format::Contextual { st, .. } | Format::Anchors { st, .. }) => {
                    self.fast(index).is_some_and(|f| f.may_act(&st, acts, glyphs(), num_glyphs))
                }
                (Compiled::Pairs(list), Format::Pairs(pairs)) => {
                    marked(&|k| !list.range(k).is_empty(), &|g| pairs.as_chunks::<6>().0.iter().any(|p| u16::from_be_bytes([p[0], p[1]]) == g))
                }
                (Compiled::Offsets(m, _), Format::Classes { left, .. }) => marked(&|k| m.marked(k), &|g| left.get(g, num_glyphs).is_some()),
                (Compiled::Indices(m, _), Format::Table { rows, .. }) => marked(&|k| m.marked(k), &|g| rows.get(g, num_glyphs).is_some()),
                _ => false,
            };
        }
        match self.format {
            Format::Pairs(pairs) => {
                let mut left: Vec<u16> = pairs.as_chunks::<6>().0.iter().map(|p| u16::from_be_bytes([p[0], p[1]])).collect();
                left.sort_unstable();
                glyphs().any(|g| left.binary_search(&g).is_ok())
            }
            Format::Classes { left, .. } => glyphs().any(|g| left.get(g, num_glyphs).is_some()),
            Format::OldClasses { left, .. } => glyphs().any(|g| {
                let i = g.wrapping_sub(u16_(d, left).unwrap_or(0)) as usize;
                i < u16_(d, left + 2).unwrap_or(0) as usize && u16_(d, left + 4 + i * 2).is_some_and(|c| c != 1)
            }),
            Format::Indexed { glyphs: n, .. } => n > 0 && !buf.info.is_empty(),
            Format::Table { rows, .. } => glyphs().any(|g| rows.get(g, num_glyphs).is_some()),
            Format::Contextual { st, .. } | Format::Anchors { st, .. } => st.may_start(acts, glyphs(), num_glyphs),
            Format::Other => false,
        }
    }
}

/// Pair kerning: each glyph with the kerning feature and the next glyph that is not a mark or
/// a default ignorable; a next glyph without the feature ends the pair.
fn kern_pairs(buf: &mut Buffer, cx: &Cx) {
    let mask = cx.kern_mask;
    let n = buf.len();
    let mut i = 0;
    while i < n {
        if buf.info[i].mask & mask == 0 {
            i += 1;
            continue;
        }
        let mut j = i + 1;
        while j < n && (buf.info[j].is_mark() || buf.info[j].flags & flag::IGNORABLE != 0) {
            j += 1;
        }
        if j >= n {
            break;
        }
        if buf.info[j].mask & mask == 0 {
            i = j + 1;
            continue;
        }
        let k = cx.pair(buf.info[i].glyph, buf.info[j].glyph);
        if k != 0 {
            if cx.sub.cross {
                let p = &mut buf.pos[j];
                if k == RESET_CROSS {
                    p.attach = Attach::None;
                    p.y_offset = 0.0;
                } else {
                    p.y_offset = k as f32;
                }
            } else {
                let k1 = k >> 1;
                let k2 = k - k1;
                buf.pos[i].x_advance += k1 as f32;
                buf.pos[j].x_advance += k2 as f32;
                buf.pos[j].x_offset += k2 as f32;
            }
        }
        i = j;
    }
}

/// Adds a format 1 action value to a pushed glyph.
fn kern_value(p: &mut GlyphPos, v: i32, cross: bool, kerned: bool) {
    if cross {
        if v == RESET_CROSS {
            p.attach = Attach::None;
            p.y_offset = 0.0;
        } else if p.attach != Attach::None {
            p.y_offset += v as f32;
        }
    } else if kerned {
        p.x_advance += v as f32;
        p.x_offset += v as f32;
    }
}

// Format 1.

const PUSH: u16 = 0x8000;
/// In `kern` format 1 entries: the byte offset of the action list in the subtable's state table.
const VALUE_OFFSET: u16 = 0x3FFF;

struct Contextual<'c, 'x, 'a> {
    cx: &'c Cx<'x, 'a>,
    extended: bool,
    st: StateTable<'a>,
    /// Offset of the value array in the state table's data.
    actions: usize,
    stack: [usize; 8],
    depth: usize,
    /// `kerx`: the next slot of the ring of the last eight pushed glyphs.
    top: usize,
}

impl Contextual<'_, '_, '_> {
    /// Whether the entry has an action list.
    fn acts(e: &Entry, extended: bool) -> bool {
        if extended { e.u16(0) != 0xFFFF } else { e.flags & VALUE_OFFSET != 0 }
    }

    fn act(&mut self, run: &mut Run, e: &Entry) {
        let data = self.st.data();
        let len = run.buf.len();
        let cross = self.cx.sub.cross;
        let tuples = self.cx.sub.tuples.max(1) as usize;
        if self.extended {
            let mut at = self.actions + e.u16(0) as usize * 2;
            let mut cursor = self.top;
            while self.depth > 0 {
                if !run.spend(1) {
                    return;
                }
                let Some(v) = i16_(data, at) else {
                    self.depth = 0;
                    return;
                };
                // A list ends with a single -1.
                if v == -1 {
                    break;
                }
                if tuples > 1 && data.get(at..at + tuples * 2).is_none() {
                    self.depth = 0;
                    return;
                }
                cursor = (cursor + 7) % 8;
                let idx = self.stack[cursor];
                at += tuples * 2;
                if idx < len {
                    let kerned = run.buf.info[idx].mask & self.cx.kern_mask != 0;
                    kern_value(&mut run.buf.pos[idx], v as i32, cross, kerned);
                }
            }
        } else {
            // The flags hold the list's byte offset; it can't start before the value array.
            let offset = (e.flags & VALUE_OFFSET) as usize;
            let Some(rel) = offset.checked_sub(self.actions) else {
                self.depth = 0;
                return;
            };
            let mut at = self.actions + rel / 2 * 2;
            if data.get(at..at + self.depth * 2).is_none() {
                self.depth = 0;
                return;
            }
            while self.depth > 0 {
                self.depth -= 1;
                let idx = self.stack[self.depth];
                let v = i16_(data, at).unwrap_or(0) as i32;
                at += 2;
                if idx >= len {
                    continue;
                }
                // The last value of a list has its low bit set.
                let last = v & 1 != 0;
                let kerned = run.buf.info[idx].mask & self.cx.kern_mask != 0;
                kern_value(&mut run.buf.pos[idx], v & !1, cross, kerned);
                if last {
                    break;
                }
            }
        }
    }
}

impl Machine for Contextual<'_, '_, '_> {
    fn idle(&self, e: &Entry) -> bool {
        e.flags & PUSH == 0 && !Contextual::acts(e, self.extended)
    }

    fn transition(&mut self, run: &mut Run, e: &Entry) {
        if e.flags & PUSH != 0 {
            if self.extended {
                self.stack[self.top] = run.idx;
                self.top = (self.top + 1) % 8;
                self.depth = (self.depth + 1).min(8);
            } else if self.depth < 8 {
                self.stack[self.depth] = run.idx;
                self.depth += 1;
            } else {
                self.depth = 0;
            }
        }
        if Contextual::acts(e, self.extended) && self.depth > 0 {
            self.act(run, e);
        }
    }
}

// Format 4.

const MARK: u16 = 0x8000;
const CONTROL_POINTS: u32 = 0;
const ANCHOR_POINTS: u32 = 1;

struct Anchors<'c, 'x, 'a> {
    cx: &'c Cx<'x, 'a>,
    mark: Option<usize>,
}

impl Anchors<'_, '_, '_> {
    /// Places the current glyph on the marked one; `false` when a control point is missing.
    fn attach(&self, run: &mut Run, mark: usize, e: &Entry) -> bool {
        let Format::Anchors { st, action, data } = self.cx.sub.format else { return true };
        let idx = run.idx;
        let len = run.buf.len();
        if mark.abs_diff(idx) > i16::MAX as usize {
            run.buf.pos[idx].attach = Attach::None;
            return true;
        }
        let table = st.data();
        let index = e.u16(0) as usize;
        let (mark_glyph, glyph) = (run.buf.info[mark].glyph, run.buf.info[idx].glyph);
        let (dx, dy) = match action {
            CONTROL_POINTS | ANCHOR_POINTS => {
                let at = data + index * 4;
                let (Some(a), Some(b)) = (u16_(table, at), u16_(table, at + 2)) else { return false };
                if action == CONTROL_POINTS {
                    if !run.spend(512) {
                        return false;
                    }
                    let point = |g: u16, i: u16| self.cx.font.glyf_points(g, self.cx.coords)?.points.get(i as usize).copied();
                    let (Some(m), Some(c)) = (point(mark_glyph, a), point(glyph, b)) else {
                        return false;
                    };
                    (m.0.round() - c.0.round(), m.1.round() - c.1.round())
                } else {
                    let m = anchor(self.cx.ankr, mark_glyph, a, self.cx.num_glyphs);
                    let c = anchor(self.cx.ankr, glyph, b, self.cx.num_glyphs);
                    ((m.0 - c.0) as f32, (m.1 - c.1) as f32)
                }
            }
            2 => {
                let at = data + index * 8;
                let v: Option<Vec<i16>> = (0..4).map(|k| i16_(table, at + k * 2)).collect();
                let Some(v) = v else { return false };
                ((v[0] as i32 - v[2] as i32) as f32, (v[1] as i32 - v[3] as i32) as f32)
            }
            _ => (0.0, 0.0),
        };
        let p = &mut run.buf.pos[idx];
        p.x_offset = dx;
        p.y_offset = dy;
        p.attach = Attach::Mark(self.cx.logical(mark, len));
        true
    }
}

impl Machine for Anchors<'_, '_, '_> {
    fn idle(&self, e: &Entry) -> bool {
        e.flags & MARK == 0 && e.u16(0) == 0xFFFF
    }

    fn transition(&mut self, run: &mut Run, e: &Entry) {
        if let Some(mark) = self.mark
            && e.u16(0) != 0xFFFF
            && run.idx < run.buf.len()
            && !self.attach(run, mark, e)
        {
            return;
        }
        if e.flags & MARK != 0 {
            self.mark = Some(run.idx);
        }
    }
}

/// Anchor `i` of `glyph` in `ankr` ((0, 0) when there is none).
fn anchor(ankr: Option<&[u8]>, glyph: u16, i: u16, num_glyphs: u16) -> (i32, i32) {
    let get = || -> Option<(i32, i32)> {
        let a = ankr?;
        let lookup = a.get(u32_(a, 4)? as usize..)?;
        let anchors = u32_(a, 8)? as usize;
        let off = Lookup::new(lookup, 2).get(glyph, num_glyphs)? as usize;
        let at = anchors.checked_add(off)?;
        if i as u32 >= u32_(a, at)? {
            return None;
        }
        let p = at + 4 + i as usize * 4;
        Some((i16_(a, p)? as i32, i16_(a, p + 2)? as i32))
    };
    get().unwrap_or((0, 0))
}
