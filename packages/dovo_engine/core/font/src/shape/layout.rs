//! The OpenType layout common table formats shared by GSUB and GPOS: script and language systems,
//! features, lookups with their flags, coverage and class definitions, device and variation index
//! tables, and feature variations.
//!
//! Every structure is bounds-checked when it is parsed; reads inside a parsed structure go through
//! checked accessors as well, so a damaged table gives "no match", never a panic.

use crate::parse::{Tag, i16_at, u16_at, u32_at};
use std::sync::OnceLock;
use std::sync::atomic::{AtomicUsize, Ordering};
use crate::var::store::ItemVariationStore;

#[inline]
pub(super) fn u16_(data: &[u8], at: usize) -> Option<u16> {
    u16_at(data, at).ok()
}
#[inline]
pub(super) fn i16_(data: &[u8], at: usize) -> Option<i16> {
    i16_at(data, at).ok()
}
#[inline]
pub(super) fn u32_(data: &[u8], at: usize) -> Option<u32> {
    u32_at(data, at).ok()
}

/// The table `data[at..]` that a 16-bit offset at `field` points to, relative to `data`'s start;
/// `None` for a null or out-of-range offset.
pub(super) fn offset16(data: &[u8], field: usize) -> Option<&[u8]> {
    let at = u16_(data, field)? as usize;
    if at == 0 { None } else { data.get(at..) }
}

pub(super) fn offset32(data: &[u8], field: usize) -> Option<&[u8]> {
    let at = u32_(data, field)? as usize;
    if at == 0 { None } else { data.get(at..) }
}

/// A coverage table: a sorted glyph array (format 1) or sorted glyph ranges (format 2).
#[derive(Clone, Copy, Debug)]
pub(super) enum Coverage<'a> {
    Glyphs(&'a [u8]),
    Ranges(&'a [u8]),
}

impl<'a> Coverage<'a> {
    pub fn parse(data: &'a [u8]) -> Option<Coverage<'a>> {
        let count = u16_(data, 2)? as usize;
        match u16_(data, 0)? {
            1 => Some(Coverage::Glyphs(data.get(4..4 + count * 2)?)),
            2 => Some(Coverage::Ranges(data.get(4..4 + count * 6)?)),
            _ => None,
        }
    }

    /// The coverage table at a 16-bit offset in `data`.
    pub fn at(data: &'a [u8], field: usize) -> Option<Coverage<'a>> {
        Coverage::parse(offset16(data, field)?)
    }

    pub const EMPTY: Coverage<'static> = Coverage::Glyphs(&[]);

    /// The table's last glyph: the highest covered when it is sorted as the format requires.
    pub fn last(&self) -> Option<u16> {
        match *self {
            Coverage::Glyphs(a) => a.as_chunks::<2>().0.last().map(|&c| u16::from_be_bytes(c)),
            Coverage::Ranges(a) => a.as_chunks::<6>().0.last().map(|r| u16::from_be_bytes([r[2], r[3]])),
        }
    }

    /// The glyph's coverage index.
    pub fn get(&self, glyph: u16) -> Option<u16> {
        match *self {
            Coverage::Glyphs(a) => {
                let (mut lo, mut hi) = (0usize, a.len() / 2);
                while lo < hi {
                    let mid = (lo + hi) / 2;
                    let g = u16::from_be_bytes([a[mid * 2], a[mid * 2 + 1]]);
                    match g.cmp(&glyph) {
                        std::cmp::Ordering::Less => lo = mid + 1,
                        std::cmp::Ordering::Greater => hi = mid,
                        std::cmp::Ordering::Equal => return Some(mid as u16),
                    }
                }
                None
            }
            Coverage::Ranges(a) => {
                let (mut lo, mut hi) = (0usize, a.len() / 6);
                while lo < hi {
                    let mid = (lo + hi) / 2;
                    let r = &a[mid * 6..mid * 6 + 6];
                    let start = u16::from_be_bytes([r[0], r[1]]);
                    let end = u16::from_be_bytes([r[2], r[3]]);
                    if glyph < start {
                        hi = mid;
                    } else if glyph > end {
                        lo = mid + 1;
                    } else {
                        let first = u16::from_be_bytes([r[4], r[5]]);
                        return Some(first.wrapping_add(glyph - start));
                    }
                }
                None
            }
        }
    }

    /// Whether a glyph's coverage index is its rank among the covered glyphs: glyphs sorted
    /// without repeats, ranges sorted apart with consecutive start indexes.
    pub fn is_ranked(&self) -> bool {
        match *self {
            Coverage::Glyphs(a) => a.as_chunks::<2>().0.windows(2).all(|w| u16::from_be_bytes(w[0]) < u16::from_be_bytes(w[1])),
            Coverage::Ranges(a) => {
                let mut next = 0u32;
                let mut index = 0u32;
                a.as_chunks::<6>().0.iter().all(|r| {
                    let (start, end, first) = (u16::from_be_bytes([r[0], r[1]]) as u32, u16::from_be_bytes([r[2], r[3]]) as u32, u16::from_be_bytes([r[4], r[5]]) as u32);
                    let ok = start >= next && start <= end && first == index;
                    next = end + 1;
                    index += end + 1 - start;
                    ok
                })
            }
        }
    }

    /// Sets the bits of the covered glyphs in `set` (glyph `g` is bit `g % 64` of word `g / 64`);
    /// false, leaving `set` partly filled, when a glyph lies past it.
    pub fn add_to_set(&self, set: &mut [u64]) -> bool {
        let mut add = |g: u16| match set.get_mut(g as usize / 64) {
            Some(w) => {
                *w |= 1 << (g % 64);
                true
            }
            None => false,
        };
        match *self {
            Coverage::Glyphs(a) => a.as_chunks::<2>().0.iter().all(|&c| add(u16::from_be_bytes(c))),
            Coverage::Ranges(a) => a.as_chunks::<6>().0.iter().all(|r| {
                let (start, end) = (u16::from_be_bytes([r[0], r[1]]), u16::from_be_bytes([r[2], r[3]]));
                (start..=end).all(&mut add)
            }),
        }
    }

    pub fn add_to_digest(&self, digest: &mut Digest) {
        match *self {
            Coverage::Glyphs(a) => a.as_chunks::<2>().0.iter().for_each(|&c| digest.add(u16::from_be_bytes(c))),
            Coverage::Ranges(a) => {
                for r in a.as_chunks::<6>().0 {
                    let (start, end) = (u16::from_be_bytes([r[0], r[1]]), u16::from_be_bytes([r[2], r[3]]));
                    digest.add_range(start, end.max(start));
                }
            }
        }
    }
}

/// A summary of a set of glyphs: one 64-bit mask per granularity, bit `(glyph >> shift) % 64`.
/// A glyph whose bit is clear in any mask is not in the set, and two sets with no bit in common
/// in any mask have no glyph in common. Text glyphs cluster in id ranges, so the coarse masks
/// reject what the fine one can't.
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub(super) struct Digest([u64; 3]);

const DIGEST_SHIFTS: [u32; 3] = [0, 4, 9];

impl Digest {
    pub fn add(&mut self, glyph: u16) {
        for (m, s) in self.0.iter_mut().zip(DIGEST_SHIFTS) {
            *m |= 1 << ((glyph as u32 >> s) & 63);
        }
    }

    /// Adds `start..=end`.
    pub fn add_range(&mut self, start: u16, end: u16) {
        for (m, s) in self.0.iter_mut().zip(DIGEST_SHIFTS) {
            let (lo, hi) = (start as u32 >> s, end as u32 >> s);
            if hi - lo >= 63 {
                *m = u64::MAX;
                continue;
            }
            let (l, h) = (lo & 63, hi & 63);
            *m |= if l <= h { (u64::MAX >> (63 - (h - l))) << l } else { (u64::MAX << l) | (u64::MAX >> (63 - h)) };
        }
    }

    #[inline]
    pub fn may_have(&self, glyph: u16) -> bool {
        self.0.iter().zip(DIGEST_SHIFTS).all(|(m, s)| m >> ((glyph as u32 >> s) & 63) & 1 != 0)
    }

    pub fn merge(&mut self, other: &Digest) {
        self.0.iter_mut().zip(&other.0).for_each(|(a, b)| *a |= b);
    }

    pub fn may_meet(&self, other: &Digest) -> bool {
        self.0.iter().zip(&other.0).all(|(a, b)| a & b != 0)
    }
}

/// The glyphs a buffer has held: exactly, as a bit set, and as a digest for lookups without an
/// exact start set.
#[derive(Clone, Debug, Default)]
pub(super) struct GlyphSet {
    digest: Digest,
    bits: Vec<u64>,
}

impl GlyphSet {
    pub fn of(glyphs: impl Iterator<Item = u16>) -> GlyphSet {
        let mut set = GlyphSet::default();
        glyphs.for_each(|g| set.add(g));
        set
    }

    #[inline]
    pub fn add(&mut self, glyph: u16) {
        self.digest.add(glyph);
        let w = glyph as usize / 64;
        if w >= self.bits.len() {
            self.bits.resize(w + 1, 0);
        }
        self.bits[w] |= 1 << (glyph % 64);
    }
}

/// A class definition: classes for a run of glyphs (format 1) or for glyph ranges (format 2).
/// Glyphs not listed are class 0.
#[derive(Clone, Copy, Debug, Default)]
pub(super) enum ClassDef<'a> {
    #[default]
    Empty,
    Array { start: u16, classes: &'a [u8] },
    Ranges(&'a [u8]),
}

impl<'a> ClassDef<'a> {
    pub fn parse(data: &'a [u8]) -> Option<ClassDef<'a>> {
        match u16_(data, 0)? {
            1 => {
                let start = u16_(data, 2)?;
                let count = u16_(data, 4)? as usize;
                Some(ClassDef::Array { start, classes: data.get(6..6 + count * 2)? })
            }
            2 => {
                let count = u16_(data, 2)? as usize;
                Some(ClassDef::Ranges(data.get(4..4 + count * 6)?))
            }
            _ => None,
        }
    }

    /// The class definition at a 16-bit offset; a null or damaged one puts every glyph in class 0.
    pub fn at(data: &'a [u8], field: usize) -> ClassDef<'a> {
        offset16(data, field).and_then(ClassDef::parse).unwrap_or_default()
    }

    pub fn get(&self, glyph: u16) -> u16 {
        match *self {
            ClassDef::Empty => 0,
            ClassDef::Array { start, classes } => {
                let i = glyph.wrapping_sub(start) as usize;
                if glyph < start || i >= classes.len() / 2 {
                    0
                } else {
                    u16::from_be_bytes([classes[i * 2], classes[i * 2 + 1]])
                }
            }
            ClassDef::Ranges(a) => {
                let (mut lo, mut hi) = (0usize, a.len() / 6);
                while lo < hi {
                    let mid = (lo + hi) / 2;
                    let r = &a[mid * 6..mid * 6 + 6];
                    if glyph < u16::from_be_bytes([r[0], r[1]]) {
                        hi = mid;
                    } else if glyph > u16::from_be_bytes([r[2], r[3]]) {
                        lo = mid + 1;
                    } else {
                        return u16::from_be_bytes([r[4], r[5]]);
                    }
                }
                0
            }
        }
    }
}

/// The adjustment a device or variation index table at `field` (a 16-bit offset from `base`)
/// gives at `coords`. Device tables proper adjust for pixel sizes; shaping happens in font units
/// with no pixel size, so only variation index tables (delta format 0x8000) contribute.
pub(super) fn device_delta(base: &[u8], field: usize, coords: &[i16], store: Option<&ItemVariationStore>) -> f32 {
    let (Some(store), Some(t)) = (store, offset16(base, field)) else { return 0.0 };
    if coords.is_empty() || u16_(t, 4) != Some(0x8000) {
        return 0.0;
    }
    match (u16_(t, 0), u16_(t, 2)) {
        (Some(outer), Some(inner)) => store.delta(outer, inner, coords),
        _ => 0.0,
    }
}

pub(super) mod lookup_flag {
    pub const RIGHT_TO_LEFT: u16 = 0x0001;
    pub const IGNORE_BASE: u16 = 0x0002;
    pub const IGNORE_LIGATURES: u16 = 0x0004;
    pub const IGNORE_MARKS: u16 = 0x0008;
    pub const USE_MARK_FILTERING_SET: u16 = 0x0010;
    pub const MARK_ATTACHMENT_TYPE: u16 = 0xFF00;
}

/// One subtable of a lookup, extension subtables already resolved.
#[derive(Clone, Copy, Debug)]
pub(super) struct Subtable<'a> {
    pub kind: u16,
    pub data: &'a [u8],
    /// The coverage of the glyph the subtable starts at, when it has one (every type except
    /// format 3 contexts, whose first input coverage is used instead).
    pub coverage: Coverage<'a>,
    /// The glyphs of `coverage`, to skip its search for most glyphs.
    pub digest: Digest,
    /// Where the same glyphs lie exactly in the lookup's `bits` (start and length in words);
    /// no words when the table's allowance was spent.
    bits: (u32, u32),
    /// Whether applying the subtable needs the glyph's coverage index (all but format 2 and 3
    /// contexts and class pairs, which only need to know the glyph is covered).
    indexed: bool,
    /// The coverage index is the glyph's rank in `bits` (counted with the lookup's `ranks`).
    ranked: bool,
    /// A class pair's first and second class definitions as arrays in the lookup's `dense`.
    classes: [Dense; 2],
    /// The subtable's compiled records in the lookup's `compiled` (`NONE` for none).
    compiled: u32,
}

/// No compiled records.
const NONE: u32 = u32::MAX;

/// A subtable's records compiled into native arrays.
#[derive(Clone, Debug)]
pub(super) enum Compiled {
    Ligatures(LigatureSets),
    Pairs(PairSets),
}

/// GPOS glyph pairs: for each coverage index, its pair set's second glyphs as a sorted array.
/// Only subtables whose sets are all whole and strictly sorted, where a search of the array finds
/// the record the font's own search would.
#[derive(Clone, Debug)]
pub(super) struct PairSets {
    /// Per coverage index, the pair set's offset in the subtable and the range of its second
    /// glyphs; offset `u32::MAX` for a set the subtable can't read.
    sets: Box<[(u32, u32, u32)]>,
    seconds: Box<[u16]>,
}

impl PairSets {
    fn new(d: &[u8], allowance: &AtomicUsize) -> Option<PairSets> {
        let (f1, f2, n) = (u16_(d, 4)?, u16_(d, 6)?, u16_(d, 8)? as usize);
        let rec = 2 + value_size(f1) + value_size(f2);
        let mut sets = Vec::with_capacity(n);
        let mut seconds = Vec::new();
        for ci in 0..n {
            let Some(at) = u16_(d, 10 + ci * 2).map(|o| o as usize).filter(|&o| o != 0 && o <= d.len()) else {
                sets.push((u32::MAX, 0, 0));
                continue;
            };
            let set = &d[at..];
            let Some(count) = u16_(set, 0).map(|c| c as usize) else {
                sets.push((u32::MAX, 0, 0));
                continue;
            };
            // A set that runs past the data or isn't strictly sorted keeps the font's search.
            if set.len() < 2 + count * rec {
                return None;
            }
            let start = seconds.len();
            let mut last = None;
            for k in 0..count {
                let g = u16_(set, 2 + k * rec)?;
                if last.is_some_and(|l| l >= g) {
                    return None;
                }
                last = Some(g);
                seconds.push(g);
            }
            sets.push((at as u32, start as u32, seconds.len() as u32));
        }
        if !Allowance::take(allowance, sets.len() * 12 + seconds.len() * 2) {
            return None;
        }
        Some(PairSets { sets: sets.into(), seconds: seconds.into() })
    }

    /// The pair set of coverage index `ci` and the record of `second` in it, as (set offset,
    /// record offset in the set past the second glyph); `None` when the set can't be read or
    /// has no record for `second`.
    #[inline]
    pub fn find(&self, ci: usize, second: u16, rec: usize) -> Option<(usize, usize)> {
        let &(at, start, end) = self.sets.get(ci)?;
        if at == u32::MAX {
            return None;
        }
        let k = self.seconds.get(start as usize..end as usize)?.binary_search(&second).ok()?;
        Some((at as usize, 2 + k * rec + 2))
    }
}

/// Bytes of a value record of `format`.
pub(super) fn value_size(format: u16) -> usize {
    (format & 0xFF).count_ones() as usize * 2
}

/// GSUB ligature sets: for each coverage index, its ligatures in the font's order, without the
/// ones that can't match (unreadable or empty).
#[derive(Clone, Debug)]
pub(super) struct LigatureSets {
    /// Per coverage index, the range of its ligatures; `u32::MAX` starts a set the subtable
    /// can't read.
    ranges: Box<[(u32, u32)]>,
    /// Each ligature's second component (the first after the glyph it starts at), its
    /// component count and its record's offset in the subtable.
    seconds: Box<[u16]>,
    counts: Box<[u16]>,
    records: Box<[u32]>,
    /// Per coverage index, whether its ligatures all have a second component; those sets also
    /// list them by second component (in font order among equal ones) over the same range.
    keyed: Box<[bool]>,
    key_seconds: Box<[u16]>,
    key_ligatures: Box<[u32]>,
}

/// A compiled ligature.
pub(super) struct Ligature<'a> {
    pub glyph: u16,
    pub count: u16,
    pub second: u16,
    /// The components after the first.
    pub components: &'a [u8],
}

impl LigatureSets {
    fn new(d: &[u8], allowance: &AtomicUsize) -> Option<LigatureSets> {
        let n = u16_(d, 4)? as usize;
        let mut ranges = Vec::with_capacity(n);
        let mut keyed = Vec::with_capacity(n);
        let (mut seconds, mut counts, mut records) = (Vec::new(), Vec::new(), Vec::new());
        let mut keys = Vec::new();
        for ci in 0..n {
            let Some(set_at) = u16_(d, 6 + ci * 2).map(|o| o as usize).filter(|&o| o != 0 && o <= d.len()) else {
                ranges.push((u32::MAX, 0));
                keyed.push(false);
                continue;
            };
            let set = &d[set_at..];
            let start = seconds.len() as u32;
            for l in 0..u16_(set, 0).unwrap_or(0) as usize {
                let Some(lig_at) = u16_(set, 2 + l * 2).filter(|&o| o != 0).map(|o| set_at + o as usize).filter(|&o| o <= d.len()) else { continue };
                let lig = &d[lig_at..];
                let (Some(_), Some(count)) = (u16_(lig, 0), u16_(lig, 2)) else { continue };
                if count == 0 || lig.get(4..4 + (count as usize - 1) * 2).is_none() {
                    continue;
                }
                seconds.push(if count > 1 { u16_(lig, 4).unwrap_or(0) } else { 0 });
                counts.push(count);
                records.push(lig_at as u32);
            }
            let end = seconds.len() as u32;
            ranges.push((start, end));
            let all_long = counts[start as usize..].iter().all(|&c| c > 1);
            keyed.push(all_long);
            let mut set_keys: Vec<(u16, u32)> = (start..end).map(|l| (seconds[l as usize], l)).collect();
            if all_long {
                set_keys.sort_unstable();
            }
            keys.extend(set_keys);
        }
        let bytes = ranges.len() * 9 + seconds.len() * 14;
        if !Allowance::take(allowance, bytes) {
            return None;
        }
        let (key_seconds, key_ligatures): (Vec<u16>, Vec<u32>) = keys.into_iter().unzip();
        Some(LigatureSets {
            ranges: ranges.into(),
            seconds: seconds.into(),
            counts: counts.into(),
            records: records.into(),
            keyed: keyed.into(),
            key_seconds: key_seconds.into(),
            key_ligatures: key_ligatures.into(),
        })
    }

    /// The ligatures of coverage index `ci` whose second component is `second`, in font order,
    /// when every ligature of the set has a second component (`None` otherwise).
    #[inline]
    pub fn by_second(&self, ci: usize, second: u16) -> Option<&[u32]> {
        if !*self.keyed.get(ci)? {
            return None;
        }
        let (start, end) = self.ranges[ci];
        let keys = &self.key_seconds[start as usize..end as usize];
        let from = keys.partition_point(|&k| k < second);
        let to = from + keys[from..].iter().take_while(|&&k| k == second).count();
        Some(&self.key_ligatures[start as usize + from..start as usize + to])
    }

    /// The ligatures of coverage index `ci`, `None` when its set can't be read.
    pub fn set(&self, ci: usize) -> Option<std::ops::Range<usize>> {
        let &(start, end) = self.ranges.get(ci)?;
        (start != u32::MAX).then_some(start as usize..end as usize)
    }

    #[inline]
    pub fn get<'d>(&self, d: &'d [u8], l: usize) -> Ligature<'d> {
        let at = self.records[l] as usize;
        let count = self.counts[l];
        Ligature {
            glyph: u16_(d, at).unwrap_or(0),
            count,
            second: self.seconds[l],
            components: d.get(at + 4..at + 4 + (count as usize - 1) * 2).unwrap_or(&[]),
        }
    }
}

/// A class definition by ranges laid out as an array: glyphs `first..first + len` at `at`.
#[derive(Clone, Copy, Debug, Default)]
struct Dense {
    at: u32,
    first: u16,
    len: u16,
}

/// What a GSUB or GPOS table may spend on lookup accelerators: words of coverage bit sets and
/// entries of class arrays. Lookups take from it as they are first used.
#[derive(Debug)]
struct Allowance {
    bits: AtomicUsize,
    classes: AtomicUsize,
    /// Bytes of compiled records.
    records: AtomicUsize,
}

impl Allowance {
    fn new() -> Allowance {
        Allowance { bits: AtomicUsize::new(SUBTABLE_BITS), classes: AtomicUsize::new(DENSE_CLASSES), records: AtomicUsize::new(COMPILED_BYTES) }
    }

    /// Takes `n` from `left` when it has them.
    fn take(left: &AtomicUsize, n: usize) -> bool {
        left.try_update(Ordering::Relaxed, Ordering::Relaxed, |v| v.checked_sub(n)).is_ok()
    }
}

impl Clone for Allowance {
    fn clone(&self) -> Allowance {
        let copy = |a: &AtomicUsize| AtomicUsize::new(a.load(Ordering::Relaxed));
        Allowance { bits: copy(&self.bits), classes: copy(&self.classes), records: copy(&self.records) }
    }
}

#[derive(Clone, Debug, Default)]
pub(super) struct Lookup<'a> {
    pub flag: u16,
    /// The mark filtering set's coverage when the flag asks for one (empty when GDEF lacks it,
    /// so every mark is skipped).
    pub filter: Option<Coverage<'a>>,
    pub subtables: Vec<Subtable<'a>>,
    /// The glyphs any subtable starts at, to reject glyphs without searching each coverage.
    pub digest: Digest,
    /// The same glyphs exactly, as a bit set, when they all lie below `EXACT_GLYPHS`.
    pub exact: Option<Box<[u64]>>,
    /// The subtables' coverages as bit sets (`Subtable::bits`).
    bits: Vec<u64>,
    /// For each word of `bits`, the subtable's covered glyphs in the words before it.
    ranks: Vec<u16>,
    /// Class pairs' class definitions as arrays (`Subtable::classes`).
    dense: Vec<u16>,
    /// Subtables' compiled records (`Subtable::compiled`).
    compiled: Vec<Compiled>,
}

/// Lookups whose start glyphs all lie below this keep them as an exact bit set (at most 2 KB).
const EXACT_GLYPHS: usize = 0x4000;

/// The words of subtable bit sets one GSUB or GPOS table may keep (256 KB); later subtables
/// search their coverage after the digest.
const SUBTABLE_BITS: usize = 32768;
/// The class array entries one table may keep (256 KB); later class pairs search their ranges.
const DENSE_CLASSES: usize = 131072;
/// The bytes of compiled records one table may keep; later subtables read the font's.
const COMPILED_BYTES: usize = 256 * 1024;

impl<'a> Lookup<'a> {
    /// The subtable's compiled records.
    #[inline]
    pub fn compiled(&self, sub: &Subtable) -> Option<&Compiled> {
        self.compiled.get(sub.compiled as usize)
    }

    /// Whether the lookup may start at a glyph of `set`.
    #[inline]
    pub fn may_meet(&self, set: &GlyphSet) -> bool {
        match &self.exact {
            Some(exact) => exact.iter().zip(&set.bits).any(|(a, b)| a & b != 0),
            None => self.digest.may_meet(&set.digest),
        }
    }

    /// The glyph's coverage index in `sub`, or 0 when the subtable doesn't use it; `None` when
    /// the glyph isn't covered.
    #[inline]
    pub fn coverage_index(&self, sub: &Subtable<'a>, glyph: u16) -> Option<u16> {
        let (start, words) = (sub.bits.0 as usize, sub.bits.1 as usize);
        if words > 0 {
            let w = glyph as usize / 64;
            let b = glyph % 64;
            let word = if w < words { self.bits.get(start + w).copied().unwrap_or(0) } else { 0 };
            if word >> b & 1 == 0 {
                return None;
            }
            if !sub.indexed {
                return Some(0);
            }
            if sub.ranked {
                let before = self.ranks.get(start + w).copied().unwrap_or(0);
                return Some(before + (word & ((1u64 << b) - 1)).count_ones() as u16);
            }
        } else if !sub.digest.may_have(glyph) {
            return None;
        }
        sub.coverage.get(glyph)
    }

    /// Class `k` (0 first, 1 second) of `glyph` in a class pair, when the subtable keeps it as
    /// an array.
    #[inline]
    pub fn pair_class(&self, sub: &Subtable<'a>, k: usize, glyph: u16) -> Option<u16> {
        let d = sub.classes[k];
        if d.len == 0 {
            return None;
        }
        let i = glyph.wrapping_sub(d.first) as usize;
        Some(if i < d.len as usize { self.dense.get(d.at as usize + i).copied().unwrap_or(0) } else { 0 })
    }

    /// Lays out a class definition by ranges as an array while `allowance` lasts; only sorted,
    /// disjoint ranges (which searching reads the same way).
    fn add_dense(&mut self, def: ClassDef, allowance: &AtomicUsize) -> Dense {
        let ClassDef::Ranges(a) = def else { return Dense::default() };
        let ranges: Vec<(u16, u16, u16)> =
            a.as_chunks::<6>().0.iter().map(|r| (u16::from_be_bytes([r[0], r[1]]), u16::from_be_bytes([r[2], r[3]]), u16::from_be_bytes([r[4], r[5]]))).collect();
        let (Some(first), Some(last)) = (ranges.first(), ranges.last()) else { return Dense::default() };
        let sorted = ranges.iter().all(|r| r.0 <= r.1) && ranges.windows(2).all(|w| w[0].1 < w[1].0);
        let len = (last.1 - first.0) as usize + 1;
        if !sorted || len > u16::MAX as usize || !Allowance::take(allowance, len) {
            return Dense::default();
        }
        let at = self.dense.len();
        self.dense.resize(at + len, 0);
        for &(start, end, class) in &ranges {
            let from = at + (start - first.0) as usize;
            self.dense[from..=from + (end - start) as usize].fill(class);
        }
        Dense { at: at as u32, first: first.0, len: len as u16 }
    }

    /// Adds the exact set of `coverage` to `bits` while `allowance` lasts, and its ranks.
    fn add_bits(&mut self, coverage: Coverage, allowance: &AtomicUsize) -> (u32, u32) {
        let Some(last) = coverage.last() else { return (0, 0) };
        let words = last as usize / 64 + 1;
        if !Allowance::take(allowance, words) {
            return (0, 0);
        }
        let start = self.bits.len();
        self.bits.resize(start + words, 0);
        // Unsorted coverage tables reach past their last entry: they keep the search.
        if !coverage.add_to_set(&mut self.bits[start..]) {
            self.bits.truncate(start);
            allowance.fetch_add(words, Ordering::Relaxed);
            return (0, 0);
        }
        let mut count = 0u32;
        for &w in &self.bits[start..] {
            self.ranks.push(count.min(u16::MAX as u32) as u16);
            count += w.count_ones();
        }
        (start as u32, words as u32)
    }

    #[inline]
    pub fn may_start(&self, glyph: u16) -> bool {
        match &self.exact {
            Some(set) => set.get(glyph as usize / 64).is_some_and(|w| w >> (glyph % 64) & 1 != 0),
            None => self.digest.may_have(glyph),
        }
    }

    /// Builds `exact` from the subtables' coverages.
    fn make_exact(&mut self) {
        let mut set = vec![0u64; EXACT_GLYPHS / 64];
        if self.subtables.iter().all(|s| s.coverage.add_to_set(&mut set)) {
            let used = set.iter().rposition(|&w| w != 0).map_or(0, |i| i + 1);
            set.truncate(used);
            self.exact = Some(set.into_boxed_slice());
        }
    }
}

/// GSUB or GPOS: their headers share the layout. Lookups are resolved when first used.
#[derive(Clone, Debug)]
pub(super) struct LayoutTable<'a> {
    scripts: &'a [u8],
    features: &'a [u8],
    variations: Option<&'a [u8]>,
    lookup_list: &'a [u8],
    extension: u16,
    mark_sets: Vec<Coverage<'a>>,
    /// The subtables each lookup may keep: the table's subtable limit spent in lookup order.
    allowed: Box<[u16]>,
    lookups: Box<[OnceLock<Box<Lookup<'a>>>]>,
    allowance: Allowance,
}

/// Limits for damaged or hostile tables.
const MAX_LOOKUPS: usize = 8192;
const MAX_SUBTABLES: usize = 65536;

pub(super) const EXTENSION_GSUB: u16 = 7;
pub(super) const EXTENSION_GPOS: u16 = 9;

impl<'a> LayoutTable<'a> {
    /// Parses the header. `extension` is the table's extension lookup type; `mark_sets` the
    /// GDEF mark glyph set coverages.
    pub fn parse(data: &'a [u8], extension: u16, mark_sets: &[Coverage<'a>]) -> Option<LayoutTable<'a>> {
        if u16_(data, 0)? != 1 {
            return None;
        }
        let minor = u16_(data, 2)?;
        let scripts = offset16(data, 4).unwrap_or(&[]);
        let features = offset16(data, 6).unwrap_or(&[]);
        let lookup_list = offset16(data, 8).unwrap_or(&[]);
        let variations = if minor >= 1 { offset32(data, 10) } else { None };
        let count = (u16_(lookup_list, 0).unwrap_or(0) as usize).min(MAX_LOOKUPS);
        let mut left = MAX_SUBTABLES;
        let allowed = (0..count)
            .map(|i| {
                let n = offset16(lookup_list, 2 + i * 2).and_then(|t| lookup_header(t, mark_sets)).map_or(0, |h| h.2 as usize).min(left);
                left -= n;
                n as u16
            })
            .collect();
        let lookups = (0..count).map(|_| OnceLock::new()).collect();
        Some(LayoutTable { scripts, features, variations, lookup_list, extension, mark_sets: mark_sets.to_vec(), allowed, lookups, allowance: Allowance::new() })
    }

    /// Lookup `index`, resolved on first use (empty when it is damaged).
    #[inline]
    pub fn lookup(&self, index: u16) -> Option<&Lookup<'a>> {
        let slot = self.lookups.get(index as usize)?;
        Some(slot.get_or_init(|| {
            let i = index as usize;
            let parsed = offset16(self.lookup_list, 2 + i * 2).and_then(|t| parse_lookup(t, self.extension, &self.mark_sets, self.allowed[i] as usize, &self.allowance));
            Box::new(parsed.unwrap_or_default())
        }))
    }

    /// The script table for the first of `tags` the font has, else its default script, with the
    /// tag it was found under.
    pub fn script_and_tag(&self, tags: &[Tag]) -> Option<(&'a [u8], Tag)> {
        let n = u16_(self.scripts, 0)? as usize;
        let find = |want: Tag| {
            (0..n).find_map(|i| {
                let at = 2 + i * 6;
                let tag = Tag(self.scripts.get(at..at + 4)?.try_into().ok()?);
                if tag == want { offset16(self.scripts, at + 4).map(|s| (s, tag)) } else { None }
            })
        };
        tags.iter()
            .copied()
            .chain([Tag(*b"DFLT"), Tag(*b"dflt"), Tag(*b"latn")])
            .find_map(find)
    }

    /// The language system of `script` for `language`, else its default one.
    pub fn lang_sys(script: &'a [u8], language: Option<Tag>) -> Option<&'a [u8]> {
        if let Some(want) = language {
            let n = u16_(script, 2)? as usize;
            for i in 0..n {
                let at = 4 + i * 6;
                let Some(tag) = script.get(at..at + 4) else { break };
                if tag == want.0
                    && let Some(l) = offset16(script, at + 4)
                {
                    return Some(l);
                }
            }
        }
        offset16(script, 0)
    }

    /// The feature indexes a language system enables: (required feature, others).
    pub fn lang_sys_features(lang_sys: &[u8]) -> (Option<u16>, impl Iterator<Item = u16> + '_) {
        let required = u16_(lang_sys, 2).filter(|&i| i != 0xFFFF);
        let n = u16_(lang_sys, 4).unwrap_or(0) as usize;
        (required, (0..n).filter_map(move |i| u16_(lang_sys, 6 + i * 2)))
    }

    /// The tag of feature `index`.
    pub fn feature_tag(&self, index: u16) -> Option<Tag> {
        let at = 2 + index as usize * 6;
        if index >= u16_(self.features, 0)? {
            return None;
        }
        Some(Tag(self.features.get(at..at + 4)?.try_into().ok()?))
    }

    /// The lookup indexes of feature `index`, through the feature variation substitutions active
    /// at `coords`.
    pub fn feature_lookups(&self, index: u16, substitutions: Option<&'a [u8]>) -> Vec<u16> {
        let table = substitutions
            .and_then(|s| substitute_feature(s, index))
            .or_else(|| {
                if index >= u16_(self.features, 0)? {
                    return None;
                }
                offset16(self.features, 2 + index as usize * 6 + 4)
            });
        let Some(t) = table else { return Vec::new() };
        let n = u16_(t, 2).unwrap_or(0) as usize;
        (0..n).filter_map(|i| u16_(t, 4 + i * 2)).filter(|&l| (l as usize) < self.lookups.len()).collect()
    }

    /// The feature table substitution of the first feature variation record whose conditions
    /// hold at `coords`.
    pub fn active_substitutions(&self, coords: &[i16]) -> Option<&'a [u8]> {
        let v = self.variations?;
        if u16_(v, 0)? != 1 {
            return None;
        }
        let n = (u32_(v, 4)? as usize).min(65536);
        for i in 0..n {
            let at = 8 + i * 8;
            let conditions = u32_(v, at)? as usize;
            let matched = if conditions == 0 {
                true // no condition set: always matches
            } else {
                condition_set_holds(v.get(conditions..)?, coords)
            };
            if matched {
                return offset32(v, at + 4);
            }
        }
        None
    }
}

/// Every condition of the set holds (format 1, axis ranges; an unknown format fails the set).
fn condition_set_holds(set: &[u8], coords: &[i16]) -> bool {
    let n = u16_(set, 0).unwrap_or(0) as usize;
    (0..n).all(|i| {
        let Some(c) = offset32(set, 2 + i * 4) else { return false };
        if u16_(c, 0) != Some(1) {
            return false;
        }
        let (Some(axis), Some(min), Some(max)) = (u16_(c, 2), i16_(c, 4), i16_(c, 6)) else { return false };
        let v = coords.get(axis as usize).copied().unwrap_or(0);
        min <= v && v <= max
    })
}

/// The alternate feature table for `index` in a feature table substitution.
fn substitute_feature(subst: &[u8], index: u16) -> Option<&[u8]> {
    if u16_(subst, 0)? != 1 {
        return None;
    }
    let n = u16_(subst, 4)? as usize;
    // Records are sorted by feature index.
    let (mut lo, mut hi) = (0usize, n);
    while lo < hi {
        let mid = (lo + hi) / 2;
        let f = u16_(subst, 6 + mid * 6)?;
        match f.cmp(&index) {
            std::cmp::Ordering::Less => lo = mid + 1,
            std::cmp::Ordering::Greater => hi = mid,
            std::cmp::Ordering::Equal => return offset32(subst, 6 + mid * 6 + 2),
        }
    }
    None
}

/// A lookup's type, flag, subtable count and mark filtering set.
fn lookup_header<'a>(t: &[u8], mark_sets: &[Coverage<'a>]) -> Option<(u16, u16, u16, Option<Coverage<'a>>)> {
    let kind = u16_(t, 0)?;
    let flag = u16_(t, 2)?;
    let n = u16_(t, 4)?;
    let filter = if flag & lookup_flag::USE_MARK_FILTERING_SET != 0 {
        let set = u16_(t, 6 + n as usize * 2)? as usize;
        Some(mark_sets.get(set).copied().unwrap_or(Coverage::EMPTY))
    } else {
        None
    };
    Some((kind, flag, n, filter))
}

/// A lookup with its first `allowed` subtables.
fn parse_lookup<'a>(t: &'a [u8], extension: u16, mark_sets: &[Coverage<'a>], allowed: usize, allowance: &Allowance) -> Option<Lookup<'a>> {
    let (kind, flag, _, filter) = lookup_header(t, mark_sets)?;
    let mut lookup =
        Lookup { flag, filter, subtables: Vec::with_capacity(allowed), digest: Digest::default(), exact: None, bits: Vec::new(), ranks: Vec::new(), dense: Vec::new(), compiled: Vec::new() };
    for i in 0..allowed {
        let Some(mut data) = offset16(t, 6 + i * 2) else { continue };
        let mut sub_kind = kind;
        if kind == extension {
            if u16_(data, 0) != Some(1) {
                continue;
            }
            let Some(k) = u16_(data, 2) else { continue };
            let Some(d) = offset32(data, 4) else { continue };
            if k == extension {
                continue;
            }
            sub_kind = k;
            data = d;
        }
        let Some(coverage) = first_coverage(extension, sub_kind, data) else { continue };
        let mut digest = Digest::default();
        coverage.add_to_digest(&mut digest);
        lookup.digest.merge(&digest);
        let context = if extension == EXTENSION_GSUB { matches!(sub_kind, 5 | 6) } else { matches!(sub_kind, 7 | 8) };
        let class_pair = extension == EXTENSION_GPOS && sub_kind == 2 && u16_(data, 0) == Some(2);
        let indexed = !(class_pair || context && matches!(u16_(data, 0), Some(2 | 3)));
        let sub_bits = lookup.add_bits(coverage, &allowance.bits);
        let ranked = sub_bits.1 > 0 && indexed && coverage.is_ranked();
        let classes = if class_pair {
            [ClassDef::at(data, 8), ClassDef::at(data, 10)].map(|def| lookup.add_dense(def, &allowance.classes))
        } else {
            [Dense::default(); 2]
        };
        let records = match (extension, sub_kind, u16_(data, 0)) {
            (EXTENSION_GSUB, 4, Some(1)) => LigatureSets::new(data, &allowance.records).map(Compiled::Ligatures),
            (EXTENSION_GPOS, 2, Some(1)) => PairSets::new(data, &allowance.records).map(Compiled::Pairs),
            _ => None,
        };
        let compiled = match records {
            Some(r) => {
                lookup.compiled.push(r);
                lookup.compiled.len() as u32 - 1
            }
            None => NONE,
        };
        lookup.subtables.push(Subtable { kind: sub_kind, data, coverage, digest, bits: sub_bits, indexed, ranked, classes, compiled });
    }
    lookup.bits.shrink_to_fit();
    lookup.ranks.shrink_to_fit();
    lookup.dense.shrink_to_fit();
    lookup.make_exact();
    Some(lookup)
}

/// The coverage of the first glyph a subtable matches.
fn first_coverage(extension: u16, kind: u16, data: &[u8]) -> Option<Coverage<'_>> {
    let gsub = extension == EXTENSION_GSUB;
    let (context, chained) = if gsub { (5, 6) } else { (7, 8) };
    let format = u16_(data, 0)?;
    if (kind == context || kind == chained) && format == 3 {
        if kind == context {
            return Coverage::at(data, 6);
        }
        let backtrack = u16_(data, 2)? as usize;
        return Coverage::at(data, 6 + backtrack * 2);
    }
    if !(1..=8).contains(&kind) {
        return None;
    }
    Coverage::at(data, 2)
}

#[cfg(test)]
mod tests {
    use super::*;

    /// Big-endian table builder for hand-made test tables.
    #[derive(Default)]
    struct B(Vec<u8>);
    impl B {
        fn u16(mut self, v: u16) -> B {
            self.0.extend_from_slice(&v.to_be_bytes());
            self
        }
        fn i16(self, v: i16) -> B {
            self.u16(v as u16)
        }
        fn u32(mut self, v: u32) -> B {
            self.0.extend_from_slice(&v.to_be_bytes());
            self
        }
        fn bytes(mut self, b: &[u8]) -> B {
            self.0.extend_from_slice(b);
            self
        }
    }

    fn coverage1(glyphs: &[u16]) -> Vec<u8> {
        glyphs.iter().fold(B::default().u16(1).u16(glyphs.len() as u16), |b, &g| b.u16(g)).0
    }

    #[test]
    fn coverage_formats() {
        let c = coverage1(&[3, 7, 9]);
        let c = Coverage::parse(&c).unwrap();
        assert_eq!((c.get(3), c.get(7), c.get(9), c.get(8)), (Some(0), Some(1), Some(2), None));
        let r = B::default().u16(2).u16(2).u16(10).u16(12).u16(0).u16(20).u16(20).u16(3).0;
        let r = Coverage::parse(&r).unwrap();
        assert_eq!((r.get(11), r.get(20), r.get(13), r.get(9)), (Some(1), Some(3), None, None));
        // Truncated arrays are refused at parse time.
        assert!(Coverage::parse(&B::default().u16(1).u16(5).u16(1).0).is_none());
    }

    #[test]
    fn digests_never_miss_a_glyph() {
        // Ranges that wrap around each mask, and ranges wider than a mask.
        for (start, end) in [(60u16, 70u16), (1000, 1030), (8000, 40000), (0, 0), (65535, 65535), (100, 1200)] {
            let mut d = Digest::default();
            d.add_range(start, end);
            assert!((start..=end).all(|g| d.may_have(g)), "{start}..={end}");
            let mut one = Digest::default();
            one.add(end);
            assert!(d.may_meet(&one));
        }
        let mut low = Digest::default();
        low.add_range(1, 40);
        assert!(!low.may_have(3000));
        let mut high = Digest::default();
        high.add(3000);
        assert!(!low.may_meet(&high));
    }

    #[test]
    fn class_def_formats() {
        let a = B::default().u16(1).u16(5).u16(3).u16(1).u16(2).u16(3).0;
        let a = ClassDef::parse(&a).unwrap();
        assert_eq!((a.get(4), a.get(5), a.get(7), a.get(8)), (0, 1, 3, 0));
        let r = B::default().u16(2).u16(1).u16(10).u16(20).u16(4).0;
        let r = ClassDef::parse(&r).unwrap();
        assert_eq!((r.get(9), r.get(10), r.get(20), r.get(21)), (0, 4, 4, 0));
    }

    #[test]
    fn feature_variation_conditions() {
        // One condition: axis 0 in [0.5, 1].
        let cond = B::default().u16(1).u16(0).i16(8192).i16(16384).0;
        let set = B::default().u16(1).u32(6).bytes(&cond).0;
        assert!(condition_set_holds(&set, &[16384]));
        assert!(condition_set_holds(&set, &[8192]));
        assert!(!condition_set_holds(&set, &[8191]));
        assert!(!condition_set_holds(&set, &[]));
        let unknown = B::default().u16(1).u32(6).u16(9).u16(0).0;
        assert!(!condition_set_holds(&unknown, &[0]));
    }
}
