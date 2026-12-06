//! Running lookups over the glyph buffer: the stage driver, glyph skipping by lookup flag, and
//! the sequence context matching (context and chained context lookups, reverse chaining) GSUB
//! and GPOS share.
//!
//! Work is bounded: every glyph visited, subtable tried and glyph compared costs one unit of a
//! per-call budget proportional to the text, nested lookups stop at `MAX_NESTING`, and context
//! rules longer than `MAX_CONTEXT` never match. When the budget runs out the remaining lookups
//! are skipped; the result depends only on the font and the text.

use std::cell::Cell;

use super::buffer::{Buffer, GlyphInfo, flag};
use super::stages;
use super::gdef::{Gdef, class};
use super::layout::{ClassDef, Coverage, LayoutTable, Lookup, Subtable, lookup_flag, offset16, u16_};
use super::plan::{LookupEntry, mode};

pub(super) const MAX_NESTING: u8 = 8;
pub(super) const MAX_CONTEXT: usize = 64;

/// The units of work a call may spend: generous for real fonts (a few hundred per glyph is
/// typical), capped for hostile ones.
pub(super) fn budget_for(glyphs: usize) -> u64 {
    (glyphs as u64 * 8192).clamp(1 << 18, 1 << 28)
}

pub(super) struct Applier<'p, 'a> {
    pub table: &'p LayoutTable<'a>,
    pub gdef: &'p Gdef<'a>,
    pub coords: &'p [i16],
    pub buf: &'p mut Buffer,
    pub budget: &'p mut u64,
    pub gsub: bool,
    pub rtl: bool,
}

/// A sequence of glyph conditions in a context rule.
#[derive(Clone, Copy)]
pub(super) enum Seq<'a> {
    /// Glyph ids.
    Glyphs(&'a [u8]),
    /// Class values under a class definition.
    Classes(ClassDef<'a>, &'a [u8]),
    /// Class values, with the classes of the glyphs near the rule set's first glyph kept.
    Cached(&'a ClassCache<'a>, &'a [u8]),
    /// 16-bit coverage offsets from `base`.
    Coverages(&'a [u8], &'a [u8]),
}

impl<'a> Seq<'a> {
    pub fn len(&self) -> usize {
        match self {
            Seq::Glyphs(a) | Seq::Classes(_, a) | Seq::Cached(_, a) | Seq::Coverages(_, a) => a.len() / 2,
        }
    }

    /// Whether `glyph` meets condition `k`.
    pub fn matches(&self, k: usize, glyph: u16) -> bool {
        match *self {
            Seq::Cached(c, a) => u16_(a, k * 2) == Some(c.def.get(glyph)),
            _ => self.matches_at(k, 0, glyph),
        }
    }

    /// Whether `glyph`, at buffer position `j`, meets condition `k`.
    #[inline]
    fn matches_at(&self, k: usize, j: usize, glyph: u16) -> bool {
        let at = k * 2;
        match *self {
            Seq::Glyphs(a) => u16_(a, at) == Some(glyph),
            Seq::Classes(c, a) => u16_(a, at) == Some(c.get(glyph)),
            Seq::Cached(c, a) => u16_(a, at) == Some(c.get(j, glyph)),
            Seq::Coverages(base, a) => {
                u16_(a, at).and_then(|o| base.get(o as usize..)).and_then(Coverage::parse).is_some_and(|c| c.get(glyph).is_some())
            }
        }
    }
}

/// How many glyphs on each side of a rule set's first glyph `ClassCache` keeps.
const CACHED_CLASSES: usize = 32;

/// The classes, under one class definition, of the glyphs before or after the glyph a rule set
/// is tried at: its rules look at the same glyphs, so each glyph's class is searched for once.
/// Valid while the buffer is unchanged, which holds until a rule matches and the set is left.
pub(super) struct ClassCache<'a> {
    def: ClassDef<'a>,
    origin: usize,
    classes: [Cell<u16>; CACHED_CLASSES],
}

impl<'a> ClassCache<'a> {
    pub fn new(def: ClassDef<'a>, origin: usize) -> ClassCache<'a> {
        ClassCache { def, origin, classes: [const { Cell::new(u16::MAX) }; CACHED_CLASSES] }
    }

    /// The class of `glyph` at position `j`; one cache serves positions on one side of `origin`.
    #[inline]
    fn get(&self, j: usize, glyph: u16) -> u16 {
        let Some(slot) = self.classes.get(j.abs_diff(self.origin).wrapping_sub(1)) else { return self.def.get(glyph) };
        match slot.get() {
            u16::MAX => {
                let class = self.def.get(glyph);
                slot.set(class);
                class
            }
            class => class,
        }
    }
}

/// `count` 16-bit values at `at`, as a slice (empty when truncated).
pub(super) fn array(data: &[u8], at: usize, count: usize) -> Option<&[u8]> {
    data.get(at..at + count * 2)
}

/// Whether a lookup with `flag` and mark filtering set `filter` ignores the glyph.
pub(super) fn ignores(g: &GlyphInfo, flag: u16, filter: Option<Coverage>) -> bool {
    match g.class {
        class::BASE => flag & lookup_flag::IGNORE_BASE != 0,
        class::LIGATURE => flag & lookup_flag::IGNORE_LIGATURES != 0,
        class::MARK => {
            if flag & lookup_flag::IGNORE_MARKS != 0 {
                return true;
            }
            // A mark filtering set supersedes the mark attachment type.
            if let Some(set) = filter {
                return set.get(g.glyph).is_none();
            }
            let kind = (flag & lookup_flag::MARK_ATTACHMENT_TYPE) >> 8;
            kind != 0 && g.mark_class as u16 != kind
        }
        _ => false,
    }
}

/// The glyph after the one a set of rules is tried at, found once for all of them: most rules
/// of a set differ in the glyph they name next, and are rejected by it without being matched.
#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Follower {
    /// No glyph follows (or the budget ran out): rules that name one fail.
    End,
    /// The next glyph the lookup doesn't skip, at `j`. It is no default ignorable, so a rule
    /// must name it next; `input`: it may be part of the input (feature mask and syllable allow
    /// it); `context`: it may be lookahead.
    At { j: usize, glyph: u16, input: bool, context: bool },
    /// A default ignorable comes first, which a rule may name or pass over: match rules in full.
    Any,
}

impl Follower {
    /// Whether a rule whose input names `second` after its first glyph cannot match.
    #[inline]
    pub fn rejects_second(&self, second: u16) -> bool {
        match *self {
            Follower::Any => false,
            Follower::End => true,
            Follower::At { glyph, input, .. } => !input || glyph != second,
        }
    }

    /// Whether a rule whose input after its first glyph is `input` (and lookahead `ahead`)
    /// cannot match.
    pub fn rejects(&self, input: Seq, ahead: Option<Seq>) -> bool {
        let ahead = ahead.filter(|a| a.len() > 0);
        match *self {
            Follower::Any => false,
            Follower::End => input.len() > 0 || ahead.is_some(),
            Follower::At { j, glyph, input: in_input, context } => {
                if input.len() > 0 {
                    !in_input || !input.matches_at(0, j, glyph)
                } else if let Some(a) = ahead {
                    !context || !a.matches_at(0, j, glyph)
                } else {
                    false
                }
            }
        }
    }
}

/// What matching does with a glyph between the ones a rule names.
#[derive(PartialEq, Eq)]
enum Skip {
    No,
    Yes,
    /// A default ignorable: skipped unless the rule names it.
    Maybe,
}

impl<'p, 'a> Applier<'p, 'a> {
    #[inline]
    fn spend(&mut self, n: u64) -> bool {
        if *self.budget < n {
            *self.budget = 0;
            return false;
        }
        *self.budget -= n;
        true
    }

    /// What matching does with glyph `i`. `context` is for backtrack and lookahead, where default
    /// ignorables are skipped unless the lookup's mode keeps ZWNJ; in the input sequence ZWNJ is
    /// never skipped by GSUB and ZWJ is skipped unless the mode keeps it. GPOS skips both.
    fn skip(&self, i: usize, lookup: &Lookup, e: &LookupEntry, context: bool) -> Skip {
        let g = &self.buf.info[i];
        if ignores(g, lookup.flag, lookup.filter) {
            return Skip::Yes;
        }
        if g.flags & flag::IGNORABLE == 0 {
            return Skip::No;
        }
        let zwnj = g.flags & flag::NON_JOINER != 0 && self.gsub && !(context && e.mode & mode::MANUAL_ZWNJ == 0);
        let zwj = g.cp == 0x200D && !context && e.mode & mode::MANUAL_ZWJ != 0;
        if zwnj || zwj { Skip::No } else { Skip::Maybe }
    }

    /// Whether glyph `j` may match for a lookup applied at a glyph of `syllable`: lookups that
    /// stay in the syllable match only its glyphs.
    #[inline]
    fn in_syllable(&self, e: &LookupEntry, syllable: u8, j: usize) -> bool {
        !self.gsub || e.mode & mode::PER_SYLLABLE == 0 || syllable == 0 || self.buf.info[j].syllable == syllable
    }

    /// Runs the lookups of one stage over the buffer.
    pub fn run_stage(&mut self, entries: &[LookupEntry]) {
        for e in entries {
            let Some(lookup) = self.table.lookup(e.index) else { continue };
            let t = stages::start();
            if !lookup.may_meet(&self.buf.glyphs) {
                stages::stop(stages::SKIPPED, t);
                continue;
            }
            if self.gsub && lookup.subtables.iter().all(|s| s.kind == 8) {
                self.run_reverse(lookup, e);
            } else {
                self.run_forward(lookup, e);
            }
            stages::stop(stages::lookup_stage(self.gsub, lookup.subtables.first().map(|s| s.kind)), t);
            if *self.budget == 0 {
                return;
            }
        }
    }

    fn may_apply(&self, i: usize, lookup: &Lookup, e: &LookupEntry) -> bool {
        let g = &self.buf.info[i];
        g.mask & e.mask != 0 && lookup.may_start(g.glyph) && !ignores(g, lookup.flag, lookup.filter)
    }

    fn run_forward(&mut self, lookup: &Lookup<'a>, e: &LookupEntry) {
        let mut i = 0;
        while i < self.buf.len() {
            if !self.spend(1) {
                return;
            }
            if self.may_apply(i, lookup, e)
                && let Some(next) = self.apply_lookup(lookup, e, i, 0)
            {
                i = next;
                continue;
            }
            i += 1;
        }
    }

    fn run_reverse(&mut self, lookup: &Lookup<'a>, e: &LookupEntry) {
        let mut i = self.buf.len();
        while i > 0 {
            i -= 1;
            if !self.spend(1) {
                return;
            }
            if self.may_apply(i, lookup, e) {
                self.apply_lookup(lookup, e, i, 0);
            }
        }
    }

    /// Applies the first subtable of `lookup` that matches at `pos`; the index processing goes
    /// on from, or `None` when nothing matched.
    pub fn apply_lookup(&mut self, lookup: &Lookup<'a>, e: &LookupEntry, pos: usize, depth: u8) -> Option<usize> {
        for sub in &lookup.subtables {
            if !self.spend(1) {
                return None;
            }
            let glyph = self.buf.info.get(pos)?.glyph;
            let Some(ci) = lookup.coverage_index(sub, glyph) else { continue };
            let next = if self.gsub {
                self.substitute(lookup, e, sub, ci, pos, depth)
            } else {
                self.position(lookup, e, sub, ci, pos, depth)
            };
            if next.is_some() {
                return next;
            }
        }
        None
    }

    /// The next glyph after `pos` the lookup doesn't skip, when it carries the lookup's feature.
    pub fn next_glyph(&mut self, lookup: &Lookup, e: &LookupEntry, pos: usize) -> Option<usize> {
        let mut j = pos + 1;
        while j < self.buf.len() {
            if !self.spend(1) {
                return None;
            }
            let skip = self.skip(j, lookup, e, false);
            if skip == Skip::No {
                return (self.buf.info[j].mask & e.mask != 0).then_some(j);
            }
            j += 1;
        }
        None
    }

    /// Matches `input` (the glyphs after the first) forward from `pos`, filling `out` with the
    /// positions of the first glyph and each matched one; returns the matched count. Every
    /// matched glyph must carry the lookup's feature bits.
    pub fn match_input(&mut self, lookup: &Lookup, e: &LookupEntry, pos: usize, input: Seq, out: &mut [usize; MAX_CONTEXT]) -> Option<usize> {
        let n = input.len() + 1;
        if n > MAX_CONTEXT {
            return None;
        }
        out[0] = pos;
        let syllable = self.buf.info[pos].syllable;
        let mut j = pos;
        for (i, slot) in out[1..n].iter_mut().enumerate() {
            loop {
                j += 1;
                if j >= self.buf.len() || !self.spend(1) {
                    return None;
                }
                let skip = self.skip(j, lookup, e, false);
                if skip == Skip::Yes {
                    continue;
                }
                let g = &self.buf.info[j];
                if input.matches_at(i, j, g.glyph) && g.mask & e.mask != 0 && self.in_syllable(e, syllable, j) {
                    break;
                }
                if skip == Skip::Maybe {
                    continue;
                }
                return None;
            }
            *slot = j;
        }
        Some(n)
    }

    /// The glyph rules tried at `pos` must name next (see `Follower`).
    pub fn follower(&mut self, lookup: &Lookup, e: &LookupEntry, pos: usize) -> Follower {
        let syllable = self.buf.info[pos].syllable;
        for j in pos + 1..self.buf.len() {
            if !self.spend(1) {
                return Follower::End;
            }
            let g = &self.buf.info[j];
            if ignores(g, lookup.flag, lookup.filter) {
                continue;
            }
            if g.flags & flag::IGNORABLE != 0 {
                return Follower::Any;
            }
            let context = self.in_syllable(e, syllable, j);
            return Follower::At { j, glyph: g.glyph, input: context && g.mask & e.mask != 0, context };
        }
        Follower::End
    }

    /// Matches `backtrack` backward from before `pos`.
    pub fn match_backtrack(&mut self, lookup: &Lookup, e: &LookupEntry, pos: usize, backtrack: Seq) -> bool {
        let syllable = self.buf.info[pos].syllable;
        let mut j = pos;
        for k in 0..backtrack.len() {
            loop {
                if j == 0 || !self.spend(1) {
                    return false;
                }
                j -= 1;
                let skip = self.skip(j, lookup, e, true);
                if skip == Skip::Yes {
                    continue;
                }
                if backtrack.matches_at(k, j, self.buf.info[j].glyph) && self.in_syllable(e, syllable, j) {
                    break;
                }
                if skip == Skip::Maybe {
                    continue;
                }
                return false;
            }
        }
        true
    }

    /// Matches `lookahead` forward from after `last`, for a lookup applied at `pos`.
    pub fn match_lookahead(&mut self, lookup: &Lookup, e: &LookupEntry, pos: usize, last: usize, lookahead: Seq) -> bool {
        let syllable = self.buf.info[pos].syllable;
        let mut j = last;
        for k in 0..lookahead.len() {
            loop {
                j += 1;
                if j >= self.buf.len() || !self.spend(1) {
                    return false;
                }
                let skip = self.skip(j, lookup, e, true);
                if skip == Skip::Yes {
                    continue;
                }
                if lookahead.matches_at(k, j, self.buf.info[j].glyph) && self.in_syllable(e, syllable, j) {
                    break;
                }
                if skip == Skip::Maybe {
                    continue;
                }
                return false;
            }
        }
        true
    }

    /// A sequence context subtable (GSUB 5, GPOS 7), formats 1 to 3.
    pub fn context(&mut self, lookup: &Lookup<'a>, e: &LookupEntry, sub: &Subtable<'a>, ci: u16, pos: usize, depth: u8) -> Option<usize> {
        let d = sub.data;
        match u16_(d, 0)? {
            1 | 2 => {
                let format2 = u16_(d, 0)? == 2;
                let (classes, sets_at) = if format2 { (ClassDef::at(d, 4), 8) } else { (ClassDef::Empty, 6) };
                let set_index = if format2 { classes.get(self.buf.info[pos].glyph) as usize } else { ci as usize };
                if set_index >= u16_(d, sets_at - 2)? as usize {
                    return None;
                }
                let set = offset16(d, sets_at + set_index * 2)?;
                let cache = ClassCache::new(classes, pos);
                let follower = self.follower(lookup, e, pos);
                for r in 0..u16_(set, 0)? as usize {
                    let Some(rule) = offset16(set, 2 + r * 2) else { continue };
                    let (Some(count), Some(records)) = (u16_(rule, 0), u16_(rule, 2)) else { continue };
                    let Some(input) = array(rule, 4, (count as usize).saturating_sub(1)) else { continue };
                    if count == 0 {
                        continue;
                    }
                    let input = if format2 { Seq::Cached(&cache, input) } else { Seq::Glyphs(input) };
                    if follower.rejects(input, None) {
                        continue;
                    }
                    let records_at = 4 + input.len() * 2;
                    let Some(records) = rule.get(records_at..records_at + records as usize * 4) else { continue };
                    if let Some(next) = self.apply_rule(lookup, e, pos, depth, None, input, None, records) {
                        return Some(next);
                    }
                }
                None
            }
            3 => {
                let count = u16_(d, 2)? as usize;
                let records = u16_(d, 4)? as usize;
                if count == 0 {
                    return None;
                }
                let input = Seq::Coverages(d, array(d, 8, count - 1)?);
                let records_at = 6 + count * 2;
                let records = d.get(records_at..records_at + records * 4)?;
                self.apply_rule(lookup, e, pos, depth, None, input, None, records)
            }
            _ => None,
        }
    }

    /// A chained sequence context subtable (GSUB 6, GPOS 8), formats 1 to 3.
    pub fn chained_context(&mut self, lookup: &Lookup<'a>, e: &LookupEntry, sub: &Subtable<'a>, ci: u16, pos: usize, depth: u8) -> Option<usize> {
        let d = sub.data;
        match u16_(d, 0)? {
            format @ (1 | 2) => {
                let format2 = format == 2;
                let (back, input_classes, ahead, sets_at) = if format2 {
                    (ClassDef::at(d, 4), ClassDef::at(d, 6), ClassDef::at(d, 8), 12)
                } else {
                    (ClassDef::Empty, ClassDef::Empty, ClassDef::Empty, 6)
                };
                let set_index = if format2 { input_classes.get(self.buf.info[pos].glyph) as usize } else { ci as usize };
                if set_index >= u16_(d, sets_at - 2)? as usize {
                    return None;
                }
                let set = offset16(d, sets_at + set_index * 2)?;
                // Input and lookahead lie after `pos`, backtrack before it.
                let caches = [ClassCache::new(back, pos), ClassCache::new(input_classes, pos), ClassCache::new(ahead, pos)];
                let follower = self.follower(lookup, e, pos);
                for r in 0..u16_(set, 0)? as usize {
                    let Some(rule) = offset16(set, 2 + r * 2) else { continue };
                    let Some(r) = chained_rule_parts(rule) else { continue };
                    let seq = |c, a| if format2 { Seq::Cached(c, a) } else { Seq::Glyphs(a) };
                    let (back, input, ahead) = (seq(&caches[0], r.backtrack), seq(&caches[1], r.input), seq(&caches[2], r.lookahead));
                    if follower.rejects(input, Some(ahead)) {
                        continue;
                    }
                    let next = self.apply_rule(lookup, e, pos, depth, Some(back), input, Some(ahead), r.records);
                    if next.is_some() {
                        return next;
                    }
                }
                None
            }
            3 => {
                let nb = u16_(d, 2)? as usize;
                let backtrack = array(d, 4, nb)?;
                let ni = u16_(d, 4 + nb * 2)? as usize;
                if ni == 0 {
                    return None;
                }
                let input = array(d, 6 + nb * 2 + 2, ni - 1)?;
                let at = 6 + nb * 2 + ni * 2;
                let na = u16_(d, at)? as usize;
                let lookahead = array(d, at + 2, na)?;
                let at = at + 2 + na * 2;
                let nr = u16_(d, at)? as usize;
                let records = d.get(at + 2..at + 2 + nr * 4)?;
                self.apply_rule(
                    lookup,
                    e,
                    pos,
                    depth,
                    Some(Seq::Coverages(d, backtrack)),
                    Seq::Coverages(d, input),
                    Some(Seq::Coverages(d, lookahead)),
                    records,
                )
            }
            _ => None,
        }
    }

    /// Matches a rule at `pos` and applies its sequence lookup records; the index after the
    /// matched input.
    #[allow(clippy::too_many_arguments)]
    fn apply_rule(
        &mut self,
        lookup: &Lookup<'a>,
        e: &LookupEntry,
        pos: usize,
        depth: u8,
        backtrack: Option<Seq>,
        input: Seq,
        lookahead: Option<Seq>,
        records: &[u8],
    ) -> Option<usize> {
        let mut at = [0usize; MAX_CONTEXT];
        let mut n = self.match_input(lookup, e, pos, input, &mut at)?;
        if let Some(b) = backtrack
            && !self.match_backtrack(lookup, e, pos, b)
        {
            return None;
        }
        if let Some(a) = lookahead
            && !self.match_lookahead(lookup, e, pos, at[n - 1], a)
        {
            return None;
        }
        if depth >= MAX_NESTING {
            return None;
        }
        let mut end = at[n - 1] + 1;
        for r in records.as_chunks::<4>().0 {
            let k = u16::from_be_bytes([r[0], r[1]]) as usize;
            let index = u16::from_be_bytes([r[2], r[3]]) as usize;
            if k >= n {
                continue;
            }
            let Some(nested) = self.table.lookup(index as u16) else { continue };
            // Reverse chaining substitutions only run on their own.
            if self.gsub && nested.subtables.iter().any(|s| s.kind == 8) {
                continue;
            }
            let p = at[k];
            if p >= self.buf.len() {
                continue;
            }
            let before = self.buf.len();
            if self.apply_lookup(nested, e, p, depth + 1).is_none() {
                continue;
            }
            // A nested substitution that changed the glyph count moves the positions after it:
            // glyphs it added join the input sequence after position k; glyphs a ligature took
            // leave it.
            let delta = self.buf.len() as isize - before as isize;
            if delta == 0 {
                continue;
            }
            end = (end as isize + delta).max(p as isize + 1) as usize;
            if delta > 0 {
                let add = (delta as usize).min(MAX_CONTEXT - n);
                at.copy_within(k + 1..n, k + 1 + add);
                for x in &mut at[k + 1 + add..n + add] {
                    *x += delta as usize;
                }
                for (i, x) in at[k + 1..k + 1 + add].iter_mut().enumerate() {
                    *x = p + 1 + i;
                }
                n += add;
            } else {
                let removed = ((-delta) as usize).min(n - k - 1);
                at.copy_within(k + 1 + removed..n, k + 1);
                n -= removed;
                for x in &mut at[k + 1..n] {
                    *x = (*x as isize + delta).max(0) as usize;
                }
            }
        }
        Some(end.min(self.buf.len()).max(pos + 1))
    }
}

/// The backtrack, input (after the first glyph), lookahead and records of a chained rule.
pub(super) struct ChainedRule<'a> {
    pub backtrack: &'a [u8],
    pub input: &'a [u8],
    pub lookahead: &'a [u8],
    pub records: &'a [u8],
}

pub(super) fn chained_rule_parts(rule: &[u8]) -> Option<ChainedRule<'_>> {
    let nb = u16_(rule, 0)? as usize;
    let backtrack = array(rule, 2, nb)?;
    let at = 2 + nb * 2;
    let ni = u16_(rule, at)? as usize;
    if ni == 0 {
        return None;
    }
    let input = array(rule, at + 2, ni - 1)?;
    let at = at + 2 + (ni - 1) * 2;
    let na = u16_(rule, at)? as usize;
    let lookahead = array(rule, at + 2, na)?;
    let at = at + 2 + na * 2;
    let nr = u16_(rule, at)? as usize;
    let records = rule.get(at + 2..at + 2 + nr * 4)?;
    Some(ChainedRule { backtrack, input, lookahead, records })
}
