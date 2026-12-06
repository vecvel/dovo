//! AAT lookups compiled for a plan: one table numbers every glyph some lookup of a `morx` or
//! `kerx` table lists (index 0 stands for all the others), and each lookup becomes an array of
//! its values over those numbers plus a bit per number, so a glyph's value costs two loads
//! instead of a binary search through the font's records.
//!
//! Only glyphs of the font are numbered; any other glyph id (a deleted glyph, a bad id a
//! substitution produced) still goes through the lookup's own search. A lookup whose records
//! are out of order isn't compiled: only its search tells what a glyph gets.

/// A lookup's values by glyph, in glyph order.
pub(super) type Entries = Vec<(u16, u32)>;

/// What the compiled tables of one font table may hold, in bytes.
pub(super) const BUDGET: usize = 512 * 1024;

/// The glyphs some compiled lookup lists, numbered from 1 in glyph order.
#[derive(Clone, Debug, Default)]
pub(super) struct GlyphIndex {
    of: Box<[u16]>,
    /// Numbers in use, 0 included.
    len: usize,
}

impl GlyphIndex {
    /// Numbers the glyphs of `lists` below `num_glyphs`.
    pub fn new<'l>(num_glyphs: u16, lists: impl Iterator<Item = &'l [(u16, u32)]>) -> GlyphIndex {
        let mut of = vec![0u16; num_glyphs as usize].into_boxed_slice();
        for list in lists {
            for &(g, _) in list {
                if let Some(k) = of.get_mut(g as usize) {
                    *k = 1;
                }
            }
        }
        let mut len = 1;
        for k in of.iter_mut().filter(|k| **k != 0) {
            *k = len as u16;
            len += 1;
        }
        GlyphIndex { of, len }
    }

    /// The glyph's number, `None` for a glyph outside the font.
    #[inline(always)]
    pub fn get(&self, glyph: u16) -> Option<usize> {
        self.of.get(glyph as usize).map(|&k| k as usize)
    }

    /// Numbers in use, 0 included.
    pub fn len(&self) -> usize {
        self.len
    }

    pub fn bytes(&self) -> usize {
        self.of.len() * 2
    }
}

/// A lookup over a glyph index: a value per number (a fill value where the lookup has none)
/// and a mark per number.
#[derive(Clone, Debug)]
pub(super) struct Values<T> {
    values: Box<[T]>,
    marks: Box<[u64]>,
}

impl<T: Copy> Values<T> {
    /// `f` turns a listed glyph's value into what is stored and whether the number is marked.
    pub fn new(index: &GlyphIndex, entries: &[(u16, u32)], fill: T, f: impl Fn(u32) -> (T, bool)) -> Values<T> {
        let mut values = vec![fill; index.len].into_boxed_slice();
        let mut marks = vec![0u64; index.len.div_ceil(64)].into_boxed_slice();
        for &(g, v) in entries {
            let Some(k) = index.get(g) else { continue };
            let (value, mark) = f(v);
            values[k] = value;
            if mark {
                marks[k / 64] |= 1 << (k % 64);
            }
        }
        Values { values, marks }
    }

    #[inline(always)]
    pub fn value(&self, k: usize) -> T {
        self.values[k]
    }

    #[inline(always)]
    pub fn marked(&self, k: usize) -> bool {
        self.marks[k / 64] >> (k % 64) & 1 != 0
    }

    /// Bytes for a table of `len` numbers.
    pub fn cost(len: usize) -> usize {
        len * size_of::<T>() + len.div_ceil(64) * 8
    }
}

/// The entries of the lookups to compile (`None` for one that can't) and their glyphs' numbers.
pub(super) struct Collected {
    pub index: GlyphIndex,
    pub entries: Vec<Option<Entries>>,
}

impl Collected {
    pub fn new(entries: Vec<Option<Entries>>, num_glyphs: u16) -> Collected {
        let index = if entries.iter().any(Option::is_some) {
            GlyphIndex::new(num_glyphs, entries.iter().flatten().map(|e| e.as_slice()))
        } else {
            GlyphIndex::default()
        };
        Collected { index, entries }
    }

    /// Takes `cost` bytes from `budget` when it has them.
    pub fn afford(budget: &mut usize, cost: usize) -> bool {
        let ok = cost <= *budget;
        if ok {
            *budget -= cost;
        }
        ok
    }
}
