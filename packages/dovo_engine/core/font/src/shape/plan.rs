//! The feature plan: which features are on, where in the text, and the lookups they run, stage by
//! stage, for GSUB and GPOS.
//!
//! Every feature that is on gets bits in a glyph's 32-bit mask. Features that are simply on
//! everywhere share bit 0; a feature with a value above 1, a byte range, or a per-character
//! condition gets its own bits holding its value (0 = off for that glyph). A lookup runs on a
//! glyph when the glyph's mask shares bits with the lookup's.

use super::buffer::GlyphInfo;
use super::chars::NEEDS_RTLM;
use super::layout::LayoutTable;
use super::Feature;
use crate::parse::Tag;

/// The bit every glyph carries; features on everywhere with value 1 use it.
pub(super) const GLOBAL_BIT: u32 = 1;

#[derive(Clone, Debug)]
struct Request {
    tag: Tag,
    stage: u8,
    /// The value everywhere outside `ranges` (0 = off).
    global: u32,
    /// (byte start, byte end, value).
    ranges: Vec<(usize, usize, u32)>,
    /// On only for characters flagged by the character stage ('rtlm').
    per_char: bool,
    /// Bits of its own, off everywhere until the script's model sets them on glyphs
    /// (`MaskPlan::mask`), as Arabic does for its positional forms.
    manual: bool,
    /// `mode` bits for its lookups.
    mode: u8,
}

/// How a feature's lookups match (`FeatureSet::set_mode`, `LookupEntry::mode`).
pub(super) mod mode {
    /// ZWNJ is not skipped in backtrack and lookahead (it never is in a GSUB input sequence).
    pub const MANUAL_ZWNJ: u8 = 1;
    /// ZWJ is not skipped in the input sequence (it always is in backtrack and lookahead).
    pub const MANUAL_ZWJ: u8 = 2;
    pub const MANUAL_JOINERS: u8 = MANUAL_ZWNJ | MANUAL_ZWJ;
    /// GSUB matching stays inside the syllable (`GlyphInfo::syllable`) of the glyph a lookup
    /// applies at.
    pub const PER_SYLLABLE: u8 = 4;
}

/// The features a run asks for, collected stage by stage.
#[derive(Clone, Debug, Default)]
pub(super) struct FeatureSet {
    requests: Vec<Request>,
    stage: u8,
    /// (stage, pause id): the model's pause runs after the GSUB lookups of the stage.
    pauses: Vec<(u8, u8)>,
}

impl FeatureSet {
    fn request(&mut self, tag: Tag) -> &mut Request {
        let i = match self.requests.iter().position(|r| r.tag == tag) {
            Some(i) => i,
            None => {
                let stage = self.stage;
                self.requests.push(Request { tag, stage, global: 0, ranges: Vec::new(), per_char: false, manual: false, mode: 0 });
                self.requests.len() - 1
            }
        };
        &mut self.requests[i]
    }

    /// Turns a feature on everywhere, in the current stage unless an earlier stage has it.
    pub fn enable(&mut self, tag: Tag) {
        self.request(tag).global = 1;
    }

    /// Starts the next stage: its lookups run after every lookup of the stages before.
    pub fn next_stage(&mut self) {
        self.stage += 1;
    }

    /// A feature with bits of its own that the script's model sets on the glyphs it applies to.
    pub fn enable_manual(&mut self, tag: Tag) {
        self.request(tag).manual = true;
    }

    /// Ends the current stage with a pause: the model's `pause(id)` runs on the buffer after the
    /// stage's GSUB lookups, before the next stage's.
    pub fn pause(&mut self, id: u8) {
        self.pauses.push((self.stage, id));
        self.stage += 1;
    }

    /// Adds `mode` bits to how a feature's lookups match (the feature need not be on yet).
    pub fn set_mode(&mut self, tag: Tag, bits: u8) {
        self.request(tag).mode |= bits;
    }

    /// Makes a requested feature's lookups treat U+200D ZERO WIDTH JOINER as a glyph of the input
    /// rather than pass over it, as scripts whose joining the model decides want.
    pub fn manual_zwj(&mut self, tag: Tag) {
        self.set_mode(tag, mode::MANUAL_ZWJ);
    }

    /// A feature on only for the characters the character stage flags.
    pub fn enable_per_char(&mut self, tag: Tag) {
        self.request(tag).per_char = true;
    }

    /// A caller's feature setting: everywhere when it spans the whole text, else on its range.
    pub fn user(&mut self, f: &Feature) {
        let r = self.request(f.tag);
        if f.start == 0 && f.end == usize::MAX {
            r.global = f.value;
            r.ranges.clear();
        } else if f.start < f.end {
            r.ranges.push((f.start, f.end, f.value));
        }
    }
}

/// A lookup to run and the mask bits that select the glyphs it runs on.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct LookupEntry {
    pub index: u16,
    pub mask: u32,
    /// Where the feature's value sits in the mask (alternate substitution picks by value).
    pub shift: u8,
    /// `mode` bits.
    pub mode: u8,
}

impl LookupEntry {
    /// The feature value a glyph's mask carries for this lookup.
    #[inline]
    pub fn value(&self, mask: u32) -> u32 {
        (mask & self.mask) >> self.shift
    }
}

/// The lookups of one table, stage by stage.
#[derive(Clone, Debug, Default)]
pub(super) struct TablePlan {
    /// Every stage of the feature set, empty ones included, so pauses keep their places.
    pub stages: Vec<Vec<LookupEntry>>,
    /// The script tag the table's script was found under (the default script's tag when the
    /// font has none of the run's).
    pub script: Option<Tag>,
    /// Whether the language system has a 'kern' feature that is on.
    pub has_kern: bool,
    /// The features the language system has.
    pub found: Vec<Tag>,
    /// Whether the language system has a 'mark' feature that is on.
    pub has_mark: bool,
}

#[derive(Clone, Copy, Debug)]
struct Allocated {
    shift: u8,
    mask: u32,
}

/// What `FeatureSet` becomes once the font is known.
#[derive(Clone, Debug, Default)]
pub(super) struct MaskPlan {
    global: u32,
    /// (byte start, byte end, feature mask, value bits).
    ranges: Vec<(usize, usize, u32, u32)>,
    per_char: u32,
    /// The mask of the 'kern' feature, for the `kern` table fallback.
    pub kern: u32,
    /// (tag, mask) of every feature that has bits of its own.
    own: Vec<(Tag, u32)>,
}

impl MaskPlan {
    /// The mask bits of a feature with bits of its own (manual, valued or ranged), 0 when it is
    /// off or shares the global bit.
    pub fn mask(&self, tag: Tag) -> u32 {
        self.own.iter().find(|o| o.0 == tag).map_or(0, |o| o.1)
    }

    /// The global mask: the bits every glyph starts with.
    pub fn global(&self) -> u32 {
        self.global
    }

    /// Sets every glyph's feature mask from the character it came from.
    pub fn apply(&self, info: &mut [GlyphInfo]) {
        for g in info.iter_mut() {
            g.mask = self.global;
            if g.flags & NEEDS_RTLM != 0 {
                g.mask |= self.per_char;
            }
        }
        self.apply_ranges(info);
    }

    /// The caller's settings on byte ranges, over what the script's model set.
    pub fn apply_ranges(&self, info: &mut [GlyphInfo]) {
        for &(start, end, mask, bits) in &self.ranges {
            for g in info.iter_mut() {
                let c = g.cluster as usize;
                if start <= c && c < end {
                    g.mask = (g.mask & !mask) | bits;
                }
            }
        }
    }
}

/// Gives every feature that is on its mask bits.
fn allocate(set: &FeatureSet) -> (Vec<Option<Allocated>>, MaskPlan) {
    let mut masks = MaskPlan { global: GLOBAL_BIT, ..MaskPlan::default() };
    let mut next = 1u32;
    let mut out = Vec::with_capacity(set.requests.len());
    for r in &set.requests {
        let max = r.ranges.iter().map(|x| x.2).fold(r.global.max((r.per_char || r.manual) as u32), u32::max);
        if max == 0 {
            out.push(None);
            continue;
        }
        let a = if r.global == 1 && r.ranges.is_empty() && !r.per_char && !r.manual {
            Allocated { shift: 0, mask: GLOBAL_BIT }
        } else {
            let bits = 32 - max.leading_zeros();
            if next + bits > 32 {
                out.push(None); // out of mask bits: the feature stays off
                continue;
            }
            let a = Allocated { shift: next as u8, mask: (((1u64 << bits) - 1) as u32) << next };
            next += bits;
            masks.global |= r.global << a.shift;
            if r.per_char {
                masks.per_char |= 1 << a.shift;
            }
            for &(s, e, v) in &r.ranges {
                masks.ranges.push((s, e, a.mask, v << a.shift));
            }
            masks.own.push((r.tag, a.mask));
            a
        };
        if r.tag == Tag(*b"kern") {
            masks.kern = a.mask;
        }
        out.push(Some(a));
    }
    (out, masks)
}

/// The lookups `table` runs for the features of `set` in a script and language, at `coords`.
fn table_plan(
    table: &LayoutTable,
    set: &FeatureSet,
    allocated: &[Option<Allocated>],
    script_tags: &[Tag],
    language: Option<Tag>,
    coords: &[i16],
) -> TablePlan {
    let mut plan = TablePlan { stages: vec![Vec::new(); set.stage as usize + 1], ..TablePlan::default() };
    let Some((script, tag)) = table.script_and_tag(script_tags) else { return plan };
    plan.script = Some(tag);
    let Some(lang_sys) = LayoutTable::lang_sys(script, language) else { return plan };
    let substitutions = table.active_substitutions(coords);
    let (required, indexes) = LayoutTable::lang_sys_features(lang_sys);
    let indexes: Vec<u16> = indexes.collect();
    let last_stage = set.stage;
    // (stage, lookup, mask, shift, mode)
    let mut entries: Vec<(u8, u16, u32, u8, u8)> = Vec::new();
    if let Some(req) = required {
        for l in table.feature_lookups(req, substitutions) {
            entries.push((last_stage, l, GLOBAL_BIT, 0, 0));
        }
    }
    for (r, a) in set.requests.iter().zip(allocated) {
        // The first feature of the language system with the tag.
        let Some(&index) = indexes.iter().find(|&&i| table.feature_tag(i) == Some(r.tag)) else { continue };
        plan.found.push(r.tag);
        let Some(a) = a else { continue };
        plan.has_kern |= r.tag == Tag(*b"kern");
        plan.has_mark |= r.tag == Tag(*b"mark");
        for l in table.feature_lookups(index, substitutions) {
            entries.push((r.stage, l, a.mask, a.shift, r.mode));
        }
    }
    entries.sort_by_key(|e| (e.0, e.1));
    for (stage, index, mask, shift, bits) in entries {
        while plan.stages.len() <= stage as usize {
            plan.stages.push(Vec::new());
        }
        let s = &mut plan.stages[stage as usize];
        // A lookup two features share runs once, on the glyphs of either, skipping joiners only
        // when both do (and staying in the syllable as the first feature asks).
        match s.last_mut() {
            Some(last) if last.index == index => {
                last.mask |= mask;
                last.mode |= bits & mode::MANUAL_JOINERS;
            }
            _ => s.push(LookupEntry { index, mask, shift, mode: bits }),
        }
    }
    plan
}

/// The plan for both tables.
#[derive(Clone, Debug, Default)]
pub(super) struct FeaturePlan {
    pub gsub: TablePlan,
    pub gpos: TablePlan,
    pub masks: MaskPlan,
    /// (stage, pause id), in stage order.
    pub pauses: Vec<(u8, u8)>,
    /// (feature, stage) of every feature asked for.
    stages_of: Vec<(Tag, u8)>,
}

impl FeaturePlan {
    pub fn new(
        set: &FeatureSet,
        gsub: Option<&LayoutTable>,
        gpos: Option<&LayoutTable>,
        script_tags: &[Tag],
        language: Option<Tag>,
        coords: &[i16],
    ) -> FeaturePlan {
        let (allocated, mut masks) = allocate(set);
        let plan = |t: Option<&LayoutTable>| {
            t.map(|t| table_plan(t, set, &allocated, script_tags, language, coords)).unwrap_or_default()
        };
        let (gsub, gpos) = (plan(gsub), plan(gpos));
        // A feature the font lacks has no mask for a model to set.
        for o in &mut masks.own {
            if !gsub.found.contains(&o.0) && !gpos.found.contains(&o.0) {
                o.1 = 0;
            }
        }
        let stages_of = set.requests.iter().map(|r| (r.tag, r.stage)).collect();
        FeaturePlan { gsub, gpos, masks, pauses: set.pauses.clone(), stages_of }
    }

    /// The GSUB lookups of the stage a feature runs in (empty when the font lacks it).
    pub fn gsub_stage_of(&self, tag: Tag) -> &[LookupEntry] {
        let stage = self.stages_of.iter().find(|s| s.0 == tag).map(|s| s.1 as usize);
        match stage {
            Some(s) if self.gsub.found.contains(&tag) => self.gsub.stages.get(s).map_or(&[], |v| &v[..]),
            _ => &[],
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn masks_for_values_and_ranges() {
        let mut set = FeatureSet::default();
        set.enable(Tag(*b"liga"));
        set.enable(Tag(*b"kern"));
        set.user(&Feature { tag: Tag(*b"salt"), value: 3, start: 0, end: usize::MAX });
        set.user(&Feature { tag: Tag(*b"liga"), value: 0, start: 2, end: 4 });
        set.user(&Feature { tag: Tag(*b"smcp"), value: 0, start: 0, end: usize::MAX });
        let (alloc, masks) = allocate(&set);
        let liga = alloc[0].unwrap();
        let kern = alloc[1].unwrap();
        let salt = alloc[2].unwrap();
        assert!(alloc[3].is_none());
        assert_eq!(kern.mask, GLOBAL_BIT);
        assert_eq!(masks.kern, GLOBAL_BIT);
        assert_eq!((liga.shift, liga.mask), (1, 0b10));
        assert_eq!((salt.shift, salt.mask), (2, 0b1100));
        let mut info: Vec<GlyphInfo> = (0..5).map(|i| GlyphInfo { cluster: i, ..Default::default() }).collect();
        masks.apply(&mut info);
        let e = LookupEntry { index: 0, mask: salt.mask, shift: salt.shift, mode: 0 };
        assert_eq!(e.value(info[0].mask), 3);
        assert_eq!(info[0].mask & liga.mask, liga.mask);
        assert_eq!(info[2].mask & liga.mask, 0);
        assert_eq!(info[3].mask & liga.mask, 0);
        assert_eq!(info[4].mask & liga.mask, liga.mask);
    }
}
