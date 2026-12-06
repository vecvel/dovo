//! `morx`, the extended glyph metamorphosis table (TrueType Reference Manual, chapter 6): chains
//! of subtables, each on when the chain's flags for the run's feature settings share a bit with
//! the subtable's; the five subtable types (rearrangement, contextual, ligature, noncontextual,
//! insertion); and how feature requests become chain flags (`feat` tells which features a font
//! offers and whether their settings are exclusive).
//!
//! The run stays in logical order; a subtable that processes glyphs in the other order (layout
//! order in a right-to-left run, or descending order) sees the buffer reversed. A deleted glyph
//! becomes glyph 0xFFFF (class 2 for the machines that follow) and leaves the run later
//! (`super::remove_deleted`).

use super::super::Feature;
use super::super::buffer::{Buffer, GlyphInfo};
use super::super::gdef::Gdef;
use super::super::layout::{GlyphSet, u16_, u32_};
use super::compiled::{BUDGET, Collected, GlyphIndex, Values};
use super::flag;
use super::lookup::Lookup;
use super::state::{CompiledTable, DELETED_GLYPH, Entry, Fast, Machine, RangeFlags, Run, Seen, StateTable, drive};
use crate::parse::Tag;

const MAX_CHAINS: usize = 64;
const MAX_SUBTABLES: usize = 1024;
const MAX_FEATURES: usize = 4096;

/// Coverage bits (the top byte of a subtable's coverage).
const VERTICAL: u32 = 0x8000_0000;
const BACKWARDS: u32 = 0x4000_0000;
const ALL_DIRECTIONS: u32 = 0x2000_0000;
const LOGICAL: u32 = 0x1000_0000;

#[derive(Clone, Copy, Debug)]
enum Kind<'a> {
    Rearrangement(StateTable<'a>),
    /// The state table and the substitution table's offset in it.
    Contextual(StateTable<'a>, usize),
    /// The state table and the offsets of the action, component and ligature arrays in it.
    Ligature(StateTable<'a>, [usize; 3]),
    Noncontextual(Lookup<'a>),
    /// The state table and the insertion glyph array's offset in it.
    Insertion(StateTable<'a>, usize),
    Other,
}

/// A subtable's compiled lookup: a state table's classes or the noncontextual glyph map.
#[derive(Clone, Debug)]
enum Compiled {
    Machine(CompiledTable),
    Glyphs(Values<u16>),
}

#[derive(Clone, Debug)]
struct Subtable<'a> {
    coverage: u32,
    flags: u32,
    kind: Kind<'a>,
    compiled: Option<Compiled>,
}

#[derive(Clone, Debug)]
struct Chain<'a> {
    default_flags: u32,
    /// Feature entries: type, setting, enable flags, disable flags (12 bytes each).
    features: &'a [u8],
    subtables: Vec<Subtable<'a>>,
}

#[derive(Clone, Debug)]
pub(in crate::shape) struct Morx<'a> {
    chains: Vec<Chain<'a>>,
    /// The glyphs the compiled lookups list.
    index: GlyphIndex,
}

impl<'a> Morx<'a> {
    /// The table, `None` when it is damaged anywhere in its structure (then the font shapes as
    /// if it had none).
    pub fn parse(data: &'a [u8]) -> Option<Morx<'a>> {
        let version = u16_(data, 0)?;
        let n = u32_(data, 4)? as usize;
        if version == 0 || n > MAX_CHAINS {
            return None;
        }
        let mut chains = Vec::with_capacity(n);
        let mut at = 8usize;
        let mut total = 0usize;
        for _ in 0..n {
            let default_flags = u32_(data, at)?;
            let length = u32_(data, at + 4)? as usize;
            let n_features = u32_(data, at + 8)? as usize;
            let n_subtables = u32_(data, at + 12)? as usize;
            let end = at.checked_add(length)?;
            if length < 16 || end > data.len() || n_features > MAX_FEATURES {
                return None;
            }
            total += n_subtables;
            if total > MAX_SUBTABLES {
                return None;
            }
            let features = data.get(at + 16..at + 16 + n_features * 12)?;
            let mut s = at + 16 + n_features * 12;
            let mut subtables = Vec::with_capacity(n_subtables);
            for _ in 0..n_subtables {
                let len = u32_(data, s)? as usize;
                let coverage = u32_(data, s + 4)?;
                let flags = u32_(data, s + 8)?;
                if len < 12 || s + len > end {
                    return None;
                }
                // The subtable's data reaches to the table's end: offsets past the subtable that
                // stay inside the table are read as they are.
                let body = &data[s + 12..];
                subtables.push(Subtable { coverage, flags, kind: Self::kind(coverage & 0xFF, body)?, compiled: None });
                s += len;
            }
            chains.push(Chain { default_flags, features, subtables });
            at = end;
        }
        Some(Morx { chains, index: GlyphIndex::default() })
    }

    /// Compiles the lookups of the subtables `map` turns on, within the budget.
    pub fn compile(&mut self, map: &AatMap, num_glyphs: u16) {
        let on = |sub: &Subtable, ranges: &[RangeFlags]| ranges.iter().any(|r| r.flags & sub.flags != 0) && !sub.vertical_only();
        let entries = self.chains.iter().zip(&map.chains).flat_map(|(c, ranges)| {
            c.subtables.iter().map(move |s| s.lookup().filter(|_| on(s, ranges)).and_then(|l| l.entries(num_glyphs)))
        });
        let collected = Collected::new(entries.collect(), num_glyphs);
        let index = &collected.index;
        let mut budget = BUDGET.saturating_sub(index.bytes());
        let subtables = self.chains.iter_mut().flat_map(|c| c.subtables.iter_mut());
        for (sub, entries) in subtables.zip(&collected.entries) {
            let Some(entries) = entries else { continue };
            sub.compiled = match (sub.kind, sub.state_table()) {
                (Kind::Noncontextual(_), _) if Collected::afford(&mut budget, Values::<u16>::cost(index.len())) => {
                    Some(Compiled::Glyphs(Values::new(index, entries, 0, |v| (v as u16, true))))
                }
                (_, Some(st)) => st.compile(index, entries, |e| sub.acts(e), |e| sub.actionable(e), &mut budget).map(Compiled::Machine),
                _ => None,
            };
        }
        self.index = collected.index;
    }

    fn kind(kind: u32, body: &'a [u8]) -> Option<Kind<'a>> {
        let off = |i: usize| u32_(body, 16 + i * 4).map(|o| o as usize).filter(|&o| o < body.len());
        Some(match kind {
            0 => Kind::Rearrangement(StateTable::extended(body, 0)?),
            1 => Kind::Contextual(StateTable::extended(body, 4)?, off(0)?),
            2 => Kind::Ligature(StateTable::extended(body, 2)?, [off(0)?, off(1)?, off(2)?]),
            4 => Kind::Noncontextual(Lookup::new(body, 2)),
            5 => Kind::Insertion(StateTable::extended(body, 4)?, off(0)?),
            _ => Kind::Other,
        })
    }

    /// Runs every chain over the run with the flags `map` gives it.
    pub fn apply(&self, buf: &mut Buffer, map: &AatMap, gdef: &Gdef, num_glyphs: u16, rtl: bool) {
        let mut ops = (buf.len() as u64 * 64).max(16384);
        let mut seen = (buf.len() >= 4).then(|| Seen::new(buf.info.iter().map(|g| g.glyph)));
        for (chain, ranges) in self.chains.iter().zip(&map.chains) {
            let mut reversed = false;
            for sub in &chain.subtables {
                if !ranges.iter().any(|r| r.flags & sub.flags != 0) {
                    continue;
                }
                if sub.vertical_only() {
                    continue;
                }
                let starts = match &seen {
                    Some(s) => sub.may_apply(s.glyphs.iter().copied(), &self.index, num_glyphs),
                    None => sub.may_apply(buf.info.iter().map(|g| g.glyph), &self.index, num_glyphs),
                };
                if !starts {
                    continue;
                }
                let reverse = if sub.coverage & LOGICAL != 0 {
                    sub.coverage & BACKWARDS != 0
                } else {
                    (sub.coverage & BACKWARDS != 0) != rtl
                };
                if reverse != reversed {
                    buf.info.reverse();
                    reversed = reverse;
                }
                let mut run = Run { buf: &mut *buf, idx: 0, ops: &mut ops, num_glyphs, seen: seen.as_mut() };
                sub.apply(&mut run, ranges, &self.index, gdef);
            }
            if reversed {
                buf.info.reverse();
            }
        }
        buf.glyphs = GlyphSet::of(buf.info.iter().map(|g| g.glyph));
    }

    /// The chain flags for the caller's features: for each chain, the flags of each range of
    /// clusters where the settings differ.
    pub fn map(&self, feat: Option<&[u8]>, features: &[Feature]) -> AatMap {
        let mut requests: Vec<Request> = Vec::new();
        if let Some(feat) = feat {
            for f in features {
                if let Some(mut r) = request(feat, f) {
                    r.seq = requests.len() as u32 + 1;
                    requests.push(r);
                }
            }
        }
        let mut bounds: Vec<u32> = vec![0];
        for r in &requests {
            if r.start < r.end {
                bounds.push(r.start);
                bounds.push(r.end);
            }
        }
        bounds.sort_unstable();
        bounds.dedup();
        // A range ending at the text's end needs no bound there.
        bounds.retain(|&b| b != u32::MAX);
        let mut chains: Vec<Vec<RangeFlags>> = vec![Vec::new(); self.chains.len()];
        for (k, &first) in bounds.iter().enumerate() {
            let last = bounds.get(k + 1).map_or(u32::MAX, |&b| b - 1);
            let mut active: Vec<&Request> = requests.iter().filter(|r| r.start <= first && first < r.end).collect();
            active.sort_by(|a, b| a.order(b));
            // One setting per feature type (exclusive) or per on/off pair: the last requested.
            active.dedup_by(|later, kept| later.ty == kept.ty && (later.exclusive || later.setting & !1 == kept.setting & !1));
            let settings: Vec<(u16, u16)> = active.iter().map(|r| (r.ty, r.setting)).collect();
            for (chain, out) in self.chains.iter().zip(chains.iter_mut()) {
                let flags = chain.flags(&settings);
                match out.last_mut() {
                    Some(prev) if prev.flags == flags => prev.last = last,
                    _ => out.push(RangeFlags { flags, first, last }),
                }
            }
        }
        AatMap { chains }
    }
}

impl Chain<'_> {
    fn flags(&self, settings: &[(u16, u16)]) -> u32 {
        let mut flags = self.default_flags;
        for e in self.features.as_chunks::<12>().0 {
            let ty = u16::from_be_bytes([e[0], e[1]]);
            let setting = u16::from_be_bytes([e[2], e[3]]);
            let enable = u32::from_be_bytes([e[4], e[5], e[6], e[7]]);
            let disable = u32::from_be_bytes([e[8], e[9], e[10], e[11]]);
            let on = settings.contains(&(ty, setting))
                // The old letter-case small caps setting answers the lower-case small caps request.
                || ((ty, setting) == (LETTER_CASE, 3) && settings.contains(&(LOWER_CASE, 1)));
            if on {
                flags = (flags & disable) | enable;
            }
        }
        flags
    }
}

/// The flags of every chain, by cluster range (sorted, covering every cluster).
#[derive(Clone, Debug, Default)]
pub(in crate::shape) struct AatMap {
    chains: Vec<Vec<RangeFlags>>,
}

#[derive(Clone, Copy, Debug)]
struct Request {
    ty: u16,
    setting: u16,
    exclusive: bool,
    start: u32,
    end: u32,
    seq: u32,
}

impl Request {
    fn order(&self, b: &Request) -> std::cmp::Ordering {
        self.ty
            .cmp(&b.ty)
            .then_with(|| if self.exclusive || self.setting & !1 == b.setting & !1 { std::cmp::Ordering::Equal } else { self.setting.cmp(&b.setting) })
            .then(b.seq.cmp(&self.seq))
    }
}

const LETTER_CASE: u16 = 3;
const CHARACTER_ALTERNATIVES: u16 = 17;
const LOWER_CASE: u16 = 37;

/// OpenType feature tags and the AAT feature type, the setting that turns it on and the one that
/// turns it off (TrueType Reference Manual, "Feature registry", and its OpenType equivalents),
/// sorted by tag.
const FEATURES: &[(&[u8; 4], u16, u16, u16)] = &[
    (b"afrc", 11, 1, 0),
    (b"c2pc", 38, 2, 0),
    (b"c2sc", 38, 1, 0),
    (b"calt", 36, 0, 1),
    (b"case", 33, 0, 1),
    (b"clig", 1, 18, 19),
    (b"cpsp", 33, 2, 3),
    (b"cswh", 36, 4, 5),
    (b"dlig", 1, 4, 5),
    (b"expt", 20, 10, 16),
    (b"frac", 11, 2, 0),
    (b"fwid", 22, 1, 7),
    (b"halt", 22, 6, 7),
    (b"hist", 40, 0, 1),
    (b"hkna", 34, 0, 1),
    (b"hlig", 1, 20, 21),
    (b"hngl", 23, 1, 0),
    (b"hojo", 20, 12, 16),
    (b"hwid", 22, 2, 7),
    (b"ital", 32, 2, 3),
    (b"jp04", 20, 11, 16),
    (b"jp78", 20, 2, 16),
    (b"jp83", 20, 3, 16),
    (b"jp90", 20, 4, 16),
    (b"liga", 1, 2, 3),
    (b"lnum", 21, 1, 2),
    (b"mgrk", 15, 10, 11),
    (b"nlck", 20, 13, 16),
    (b"onum", 21, 0, 2),
    (b"ordn", 10, 3, 0),
    (b"palt", 22, 5, 7),
    (b"pcap", 37, 2, 0),
    (b"pkna", 22, 0, 7),
    (b"pnum", 6, 1, 4),
    (b"pwid", 22, 0, 7),
    (b"qwid", 22, 4, 7),
    (b"rlig", 1, 0, 1),
    (b"ruby", 28, 2, 3),
    (b"sinf", 10, 4, 0),
    (b"smcp", 37, 1, 0),
    (b"smpl", 20, 1, 16),
    (b"ss01", 35, 2, 3),
    (b"ss02", 35, 4, 5),
    (b"ss03", 35, 6, 7),
    (b"ss04", 35, 8, 9),
    (b"ss05", 35, 10, 11),
    (b"ss06", 35, 12, 13),
    (b"ss07", 35, 14, 15),
    (b"ss08", 35, 16, 17),
    (b"ss09", 35, 18, 19),
    (b"ss10", 35, 20, 21),
    (b"ss11", 35, 22, 23),
    (b"ss12", 35, 24, 25),
    (b"ss13", 35, 26, 27),
    (b"ss14", 35, 28, 29),
    (b"ss15", 35, 30, 31),
    (b"ss16", 35, 32, 33),
    (b"ss17", 35, 34, 35),
    (b"ss18", 35, 36, 37),
    (b"ss19", 35, 38, 39),
    (b"ss20", 35, 40, 41),
    (b"subs", 10, 2, 0),
    (b"sups", 10, 1, 0),
    (b"swsh", 36, 2, 3),
    (b"titl", 19, 4, 0),
    (b"tnam", 20, 14, 16),
    (b"tnum", 6, 0, 4),
    (b"trad", 20, 0, 16),
    (b"twid", 22, 3, 7),
    (b"unic", 3, 14, 15),
    (b"valt", 22, 5, 7),
    (b"vert", 4, 0, 1),
    (b"vhal", 22, 6, 7),
    (b"vkna", 34, 2, 3),
    (b"vpal", 22, 5, 7),
    (b"vrt2", 4, 0, 1),
    (b"vrtr", 4, 2, 3),
    (b"zero", 14, 4, 5),
];

/// `feat`: (setting count, flags) of a feature type the font lists.
fn feat_feature(feat: &[u8], ty: u16) -> Option<(u16, u16)> {
    let n = u16_(feat, 4)? as usize;
    let (mut lo, mut hi) = (0usize, n);
    while lo < hi {
        let mid = (lo + hi) / 2;
        let at = 12 + mid * 12;
        let t = u16_(feat, at)?;
        match t.cmp(&ty) {
            std::cmp::Ordering::Less => lo = mid + 1,
            std::cmp::Ordering::Greater => hi = mid,
            std::cmp::Ordering::Equal => return Some((u16_(feat, at + 2)?, u16_(feat, at + 8)?)),
        }
    }
    None
}

/// The AAT setting a feature request asks for, when the font offers the feature.
fn request(feat: &[u8], f: &Feature) -> Option<Request> {
    let offered = |ty: u16| feat_feature(feat, ty).filter(|s| s.0 != 0);
    let start = f.start.min(u32::MAX as usize) as u32;
    let end = f.end.min(u32::MAX as usize) as u32;
    if f.tag == Tag(*b"aalt") {
        offered(CHARACTER_ALTERNATIVES)?;
        return Some(Request { ty: CHARACTER_ALTERNATIVES, setting: f.value.min(0xFFFF) as u16, exclusive: true, start, end, seq: 0 });
    }
    let i = FEATURES.binary_search_by(|m| m.0.cmp(&f.tag.0)).ok()?;
    let (_, ty, on, off) = FEATURES[i];
    let found = offered(ty).or_else(|| if (ty, on) == (LOWER_CASE, 1) { offered(LETTER_CASE) } else { None })?;
    Some(Request { ty, setting: if f.value != 0 { on } else { off }, exclusive: found.1 & 0x8000 != 0, start, end, seq: 0 })
}

/// A glyph takes a new id; with GDEF glyph classes, the new glyph's class. The deleted glyph
/// marks the glyph for removal, whatever it becomes later.
fn set_glyph(g: &mut GlyphInfo, glyph: u16, gdef: &Gdef) {
    g.glyph = glyph;
    if glyph == DELETED_GLYPH {
        g.flags |= flag::DELETED;
    }
    if gdef.has_glyph_classes() {
        Buffer::classify(g, gdef, None);
    }
}

/// `set_glyph` on the run's glyph at `at`, which the run then has seen.
fn replace(run: &mut Run, at: usize, glyph: u16, gdef: &Gdef) {
    set_glyph(&mut run.buf.info[at], glyph, gdef);
    if let Some(s) = run.seen.as_deref_mut() {
        s.add(glyph);
    }
}

impl<'a> Subtable<'a> {
    fn vertical_only(&self) -> bool {
        self.coverage & ALL_DIRECTIONS == 0 && self.coverage & VERTICAL != 0
    }

    fn state_table(&self) -> Option<StateTable<'a>> {
        match self.kind {
            Kind::Rearrangement(st) | Kind::Contextual(st, _) | Kind::Ligature(st, _) | Kind::Insertion(st, _) => Some(st),
            Kind::Noncontextual(_) | Kind::Other => None,
        }
    }

    /// The lookup to compile: the state table's classes or the glyph map.
    fn lookup(&self) -> Option<Lookup<'a>> {
        match self.kind {
            Kind::Noncontextual(l) => Some(l),
            _ => self.state_table()?.class_lookup(),
        }
    }

    /// Whether an entry of the start state starts the machine's work (besides leaving the state).
    fn acts(&self, e: &Entry) -> bool {
        match self.kind {
            Kind::Rearrangement(_) => Rearrangement::starts(e),
            Kind::Contextual(..) => e.flags & SET_MARK != 0 || e.u16(0) != 0xFFFF || e.u16(1) != 0xFFFF,
            Kind::Ligature(..) => e.flags & (SET_COMPONENT | PERFORM_ACTION) != 0,
            Kind::Insertion(..) => {
                e.flags & SET_MARK != 0 || (e.flags & (CURRENT_INSERT_COUNT | MARKED_INSERT_COUNT) != 0 && (e.u16(0) != 0xFFFF || e.u16(1) != 0xFFFF))
            }
            Kind::Noncontextual(_) | Kind::Other => false,
        }
    }

    /// Whether an entry changes the run (in any state of the machine).
    fn actionable(&self, e: &Entry) -> bool {
        let (current, marked) = (e.u16(0) != 0xFFFF, e.u16(1) != 0xFFFF);
        match self.kind {
            Kind::Rearrangement(_) => e.flags & VERB != 0,
            Kind::Contextual(..) => current || marked,
            Kind::Ligature(..) => e.flags & PERFORM_ACTION != 0,
            Kind::Insertion(..) => e.flags & (CURRENT_INSERT_COUNT | MARKED_INSERT_COUNT) != 0 && (current || marked),
            Kind::Noncontextual(_) | Kind::Other => false,
        }
    }

    fn fast<'c>(&'c self, index: &'c GlyphIndex) -> Option<Fast<'c>> {
        match &self.compiled {
            Some(Compiled::Machine(table)) => Some(Fast { index, table }),
            _ => None,
        }
    }

    /// Whether one of `glyphs` can start the subtable's work.
    fn may_apply(&self, glyphs: impl Iterator<Item = u16> + Clone, index: &GlyphIndex, num_glyphs: u16) -> bool {
        let mut glyphs = glyphs;
        if let Kind::Noncontextual(l) = self.kind {
            return match &self.compiled {
                Some(Compiled::Glyphs(map)) => glyphs.any(|g| index.get(g).map_or_else(|| l.get(g, num_glyphs).is_some(), |k| map.marked(k))),
                _ => glyphs.any(|g| l.get(g, num_glyphs).is_some()),
            };
        }
        let Some(st) = self.state_table() else { return false };
        match self.fast(index) {
            Some(f) => f.may_act(&st, |e| self.acts(e), glyphs, num_glyphs),
            None => st.may_start(|e| self.acts(e), glyphs, num_glyphs),
        }
    }

    fn apply(&self, run: &mut Run, ranges: &[RangeFlags], index: &GlyphIndex, gdef: &Gdef) {
        let flags = self.flags;
        let fast = self.fast(index);
        match self.kind {
            Kind::Rearrangement(st) => drive(&st, fast, run, ranges, flags, &mut Rearrangement::default()),
            Kind::Contextual(st, subs) => drive(&st, fast, run, ranges, flags, &mut Contextual::new(st, subs, gdef)),
            Kind::Ligature(st, arrays) => drive(&st, fast, run, ranges, flags, &mut Ligature::new(st, arrays, gdef)),
            Kind::Insertion(st, at) => drive(&st, fast, run, ranges, flags, &mut Insertion::new(st, at, gdef)),
            Kind::Noncontextual(l) => {
                let map = match &self.compiled {
                    Some(Compiled::Glyphs(map)) => Some(map),
                    _ => None,
                };
                let mut range = 0usize;
                for g in run.buf.info.iter_mut() {
                    if ranges.len() > 1 {
                        while range > 0 && g.cluster < ranges[range].first {
                            range -= 1;
                        }
                        while range + 1 < ranges.len() && g.cluster > ranges[range].last {
                            range += 1;
                        }
                        if ranges[range].flags & flags == 0 {
                            continue;
                        }
                    }
                    let v = match (map, index.get(g.glyph)) {
                        (Some(map), Some(k)) => map.marked(k).then(|| map.value(k) as u32),
                        _ => l.get(g.glyph, run.num_glyphs),
                    };
                    if let Some(v) = v {
                        set_glyph(g, v as u16, gdef);
                        if let Some(s) = run.seen.as_deref_mut() {
                            s.add(v as u16);
                        }
                    }
                }
            }
            Kind::Other => {}
        }
    }
}

/// Merges the clusters of `start..end` into their smallest, extending the range over the
/// neighbours that share its edge clusters (a merge that changes them; never before `floor`).
fn merge_clusters(info: &mut [GlyphInfo], mut start: usize, mut end: usize, floor: usize) {
    if end.saturating_sub(start) < 2 || end > info.len() {
        return;
    }
    let cluster = info[start..end].iter().map(|g| g.cluster).min().unwrap_or(0);
    if cluster != info[end - 1].cluster {
        while end < info.len() && info[end - 1].cluster == info[end].cluster {
            end += 1;
        }
    }
    if cluster != info[start].cluster {
        while floor < start && info[start - 1].cluster == info[start].cluster {
            start -= 1;
        }
    }
    info[start..end].iter_mut().for_each(|g| g.cluster = cluster);
}

/// Merges the clusters of a finished ligature `start..end` (the components and what lies
/// between them) together with the glyphs on either side that share their edge clusters.
fn merge_ligature_clusters(info: &mut [GlyphInfo], mut start: usize, mut end: usize) {
    if end.saturating_sub(start) < 2 || end > info.len() {
        return;
    }
    let cluster = info[start..end].iter().map(|g| g.cluster).min().unwrap_or(0);
    let edge = info[end - 1].cluster;
    while end < info.len() && info[end].cluster == edge {
        end += 1;
    }
    while start > 0 && info[start - 1].cluster == info[start].cluster {
        start -= 1;
    }
    info[start..end].iter_mut().for_each(|g| g.cluster = cluster);
}

// Rearrangement.

const MARK_FIRST: u16 = 0x8000;
const MARK_LAST: u16 = 0x2000;
const VERB: u16 = 0x000F;

#[derive(Default)]
struct Rearrangement {
    start: usize,
    end: usize,
}

impl Rearrangement {
    fn starts(e: &Entry) -> bool {
        e.flags & (MARK_FIRST | VERB) != 0
    }
}

impl Machine for Rearrangement {
    fn idle(&self, e: &Entry) -> bool {
        e.flags & (MARK_FIRST | MARK_LAST | VERB) == 0
    }

    fn transition(&mut self, run: &mut Run, e: &Entry) {
        let len = run.buf.info.len();
        if e.flags & MARK_FIRST != 0 {
            self.start = run.idx;
        }
        if e.flags & MARK_LAST != 0 {
            self.end = (run.idx + 1).min(len);
        }
        let verb = e.flags & VERB;
        let (start, end) = (self.start, self.end);
        if verb == 0 || start >= end || end > len {
            return;
        }
        // Glyphs moved from the start side and from the end side: 0, 1 or 2, or 2 swapped (3).
        let (l, r): (usize, usize) = match verb {
            1 => (1, 0),  // Ax => xA
            2 => (0, 1),  // xD => Dx
            3 => (1, 1),  // AxD => DxA
            4 => (2, 0),  // ABx => xAB
            5 => (3, 0),  // ABx => xBA
            6 => (0, 2),  // xCD => CDx
            7 => (0, 3),  // xCD => DCx
            8 => (1, 2),  // AxCD => CDxA
            9 => (1, 3),  // AxCD => DCxA
            10 => (2, 1), // ABxD => DxAB
            11 => (3, 1), // ABxD => DxBA
            12 => (2, 2), // ABxCD => CDxAB
            13 => (3, 2), // ABxCD => CDxBA
            14 => (2, 3), // ABxCD => DCxAB
            _ => (3, 3),  // ABxCD => DCxBA
        };
        let (nl, nr) = (l.min(2), r.min(2));
        if end - start < nl + nr || end - start > 64 {
            return;
        }
        let info = &mut run.buf.info;
        merge_clusters(info, start, (run.idx + 1).min(len), run.idx);
        merge_clusters(info, start, end, run.idx);
        let seg = &mut info[start..end];
        let mut moved: Vec<GlyphInfo> = Vec::with_capacity(seg.len());
        moved.extend_from_slice(&seg[seg.len() - nr..]);
        if r == 3 {
            moved[..2].reverse();
        }
        moved.extend_from_slice(&seg[nl..seg.len() - nr]);
        let tail = moved.len();
        moved.extend_from_slice(&seg[..nl]);
        if l == 3 {
            moved[tail..].reverse();
        }
        seg.copy_from_slice(&moved);
    }
}

// Contextual substitution.

const SET_MARK: u16 = 0x8000;

struct Contextual<'s, 'g> {
    st: StateTable<'s>,
    subs: usize,
    gdef: &'s Gdef<'g>,
    mark_set: bool,
    mark: usize,
}

impl<'s, 'g> Contextual<'s, 'g> {
    fn new(st: StateTable<'s>, subs: usize, gdef: &'s Gdef<'g>) -> Self {
        Contextual { st, subs, gdef, mark_set: false, mark: 0 }
    }

    fn substitute(&self, run: &mut Run, at: usize, table: u16) {
        if table == 0xFFFF {
            return;
        }
        let data = self.st.data();
        let Some(offset) = u32_(data, self.subs + table as usize * 4) else { return };
        let Some(lookup) = data.get(self.subs + offset as usize..) else { return };
        let Some(g) = run.buf.info.get(at).map(|g| g.glyph) else { return };
        if let Some(v) = Lookup::new(lookup, 2).get(g, run.num_glyphs) {
            replace(run, at, v as u16, self.gdef);
        }
    }
}

impl Machine for Contextual<'_, '_> {
    fn idle(&self, e: &Entry) -> bool {
        e.flags & SET_MARK == 0 && e.u16(0) == 0xFFFF && e.u16(1) == 0xFFFF
    }

    fn transition(&mut self, run: &mut Run, e: &Entry) {
        let len = run.buf.info.len();
        // At the end of the text only a mark that was set takes substitutions.
        if run.idx >= len && !self.mark_set {
            return;
        }
        self.substitute(run, self.mark, e.u16(0));
        self.substitute(run, run.idx.min(len.saturating_sub(1)), e.u16(1));
        if e.flags & SET_MARK != 0 {
            self.mark_set = true;
            self.mark = run.idx;
        }
    }
}

// Ligatures.

const SET_COMPONENT: u16 = 0x8000;
const PERFORM_ACTION: u16 = 0x2000;
const ACTION_LAST: u32 = 0x8000_0000;
const ACTION_STORE: u32 = 0x4000_0000;
/// The component stack holds this many glyphs; deeper pushes wrap around.
const STACK: usize = 64;

struct Ligature<'s, 'g> {
    st: StateTable<'s>,
    /// Offsets of the action, component and ligature arrays in the state table's data.
    arrays: [usize; 3],
    gdef: &'s Gdef<'g>,
    stack: [usize; STACK],
    depth: usize,
}

impl<'s, 'g> Ligature<'s, 'g> {
    fn new(st: StateTable<'s>, arrays: [usize; 3], gdef: &'s Gdef<'g>) -> Self {
        Ligature { st, arrays, gdef, stack: [0; STACK], depth: 0 }
    }
}

impl Machine for Ligature<'_, '_> {
    fn idle(&self, e: &Entry) -> bool {
        e.flags & (SET_COMPONENT | PERFORM_ACTION) == 0
    }

    fn transition(&mut self, run: &mut Run, e: &Entry) {
        let idx = run.idx;
        if e.flags & SET_COMPONENT != 0 {
            // A glyph pushed again (the machine stayed on it) is on the stack once.
            if self.depth > 0 && self.stack[(self.depth - 1) % STACK] == idx {
                self.depth -= 1;
            }
            self.stack[self.depth % STACK] = idx;
            self.depth += 1;
        }
        if e.flags & PERFORM_ACTION == 0 || self.depth == 0 {
            return;
        }
        let len = run.buf.info.len();
        if idx >= len {
            return;
        }
        let data = self.st.data();
        let [actions, components, ligatures] = self.arrays;
        let mut action_at = actions as u64 + e.u16(0) as u64 * 4;
        let mut cursor = self.depth;
        let mut lig_index = 0u32;
        loop {
            if cursor == 0 {
                self.depth = 0;
                break;
            }
            cursor -= 1;
            let pos = self.stack[cursor % STACK];
            if pos >= len {
                return;
            }
            let Some(action) = usize::try_from(action_at).ok().and_then(|a| u32_(data, a)) else { break };
            // A 30-bit signed offset added to the glyph id indexes the component array.
            let offset = ((action << 2) as i32) >> 2;
            let component = run.buf.info[pos].glyph as i64 + offset as i64;
            let Some(value) = usize::try_from(components as i64 + component * 2).ok().and_then(|a| u16_(data, a)) else { break };
            lig_index = lig_index.wrapping_add(value as u32);
            if action & (ACTION_STORE | ACTION_LAST) != 0 {
                let Some(lig) = u16_(data, ligatures + lig_index as usize * 2) else { break };
                replace(run, pos, lig, self.gdef);
                let lig_end = self.stack[(self.depth - 1) % STACK] + 1;
                // The components after the stored one leave the run (keeping their classes).
                while self.depth - 1 > cursor {
                    self.depth -= 1;
                    let p = self.stack[self.depth % STACK];
                    if p >= len {
                        return;
                    }
                    let g = &mut run.buf.info[p];
                    g.glyph = DELETED_GLYPH;
                    g.flags |= flag::DELETED;
                    if let Some(s) = run.seen.as_deref_mut() {
                        s.add(DELETED_GLYPH);
                    }
                }
                merge_ligature_clusters(&mut run.buf.info, self.stack[cursor % STACK], lig_end.min(len));
            }
            action_at += 4;
            if action & ACTION_LAST != 0 {
                break;
            }
        }
    }
}

// Insertion.

const CURRENT_INSERT_BEFORE: u16 = 0x0800;
const MARKED_INSERT_BEFORE: u16 = 0x0400;
const CURRENT_INSERT_COUNT: u16 = 0x03E0;
const MARKED_INSERT_COUNT: u16 = 0x001F;

struct Insertion<'s, 'g> {
    st: StateTable<'s>,
    glyphs: usize,
    gdef: &'s Gdef<'g>,
    mark: usize,
}

impl<'s, 'g> Insertion<'s, 'g> {
    fn new(st: StateTable<'s>, glyphs: usize, gdef: &'s Gdef<'g>) -> Self {
        Insertion { st, glyphs, gdef, mark: 0 }
    }

    /// Inserts `count` glyphs from the insertion array at `index` next to the glyph at `at`
    /// (before it, or after it when there is one and `before` is clear). The new glyphs copy
    /// the information of the glyph they are inserted at (or of the last glyph at the end).
    /// Returns whether the run took them.
    fn insert(&self, run: &mut Run, at: usize, index: u16, mut count: usize, before: bool) -> bool {
        let data = self.st.data();
        let start = self.glyphs + index as usize * 2;
        if data.get(start..start + count * 2).is_none() {
            count = 0;
        }
        let info = &mut run.buf.info;
        if info.is_empty() || info.len() + count > run.buf.max_len {
            return false;
        }
        let template = info[at.min(info.len() - 1)];
        let place = if at < info.len() && !before { at + 1 } else { at.min(info.len()) };
        let glyphs: Vec<u16> = (0..count).map(|k| u16_(data, start + k * 2).unwrap_or(0)).collect();
        let new = glyphs.iter().map(|&glyph| {
            let mut g = template;
            g.glyph = glyph;
            if glyph == DELETED_GLYPH {
                g.flags |= flag::DELETED;
            } else if self.gdef.has_glyph_classes() {
                Buffer::classify(&mut g, self.gdef, None);
            }
            g
        });
        info.splice(place..place, new);
        if let Some(s) = run.seen.as_deref_mut() {
            glyphs.iter().for_each(|&g| s.add(g));
        }
        true
    }
}

impl Machine for Insertion<'_, '_> {
    fn idle(&self, e: &Entry) -> bool {
        e.flags & SET_MARK == 0 && e.u16(0) == 0xFFFF && e.u16(1) == 0xFFFF
    }

    fn transition(&mut self, run: &mut Run, e: &Entry) {
        let flags = e.flags;
        let mark_at = run.idx;
        let marked = e.u16(1);
        if marked != 0xFFFF {
            let count = (flags & MARKED_INSERT_COUNT) as usize;
            if !run.spend(count as u64) {
                return;
            }
            let end = run.idx;
            if !self.insert(run, self.mark, marked, count, flags & MARKED_INSERT_BEFORE != 0) {
                return;
            }
            run.idx = end + count;
        }
        if flags & SET_MARK != 0 {
            self.mark = mark_at;
        }
        let current = e.u16(0);
        if current != 0xFFFF {
            let count = ((flags & CURRENT_INSERT_COUNT) >> 5) as usize;
            if !run.spend(count as u64) {
                return;
            }
            let end = run.idx;
            if !self.insert(run, end, current, count, flags & CURRENT_INSERT_BEFORE != 0) {
                return;
            }
            // Without "don't advance" the machine goes on after the inserted glyphs; with it, it
            // looks at what now sits at the current position.
            run.idx = if flags & super::state::DONT_ADVANCE != 0 { end } else { end + count };
        }
    }
}
