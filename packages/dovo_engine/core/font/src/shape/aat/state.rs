//! AAT state tables and the machine that runs them over a glyph run (TrueType Reference Manual,
//! "AAT state tables").
//!
//! A state table classes every glyph (0 end of text, 1 out of bounds, 2 deleted glyph, 3 end of
//! line, then the font's classes) and holds, per state and class, an entry: the next state, flags
//! and the subtable's action data. The machine starts in state 0 at the first glyph, takes the
//! entry for the glyph's class, lets the subtable act on it, moves to the entry's state and to the
//! next glyph unless the entry says "don't advance"; after the last glyph it takes the end-of-text
//! entry once more.
//!
//! Extended tables (`morx`, `kerx`) have 32-bit header fields, a lookup table for classes, 16-bit
//! state cells and state numbers. The original tables (the Apple `kern` table's state subtables)
//! have 16-bit header fields, a byte class array, byte cells and entries whose next state is a
//! byte offset into the state array; such an offset may lie before the array's first row (some
//! fonts start that way), which makes the state number negative.

use super::super::buffer::Buffer;
use super::super::layout::{u16_, u32_};
use super::lookup::Lookup;

pub(super) const END_OF_TEXT: u32 = 0;
pub(super) const OUT_OF_BOUNDS: u32 = 1;
pub(super) const DELETED: u32 = 2;
/// The glyph id that stands for a deleted glyph until deleted glyphs leave the run.
pub(super) const DELETED_GLYPH: u16 = 0xFFFF;
/// Entry flag common to every state subtable: stay on the current glyph.
pub(super) const DONT_ADVANCE: u16 = 0x4000;

#[derive(Clone, Copy, Debug)]
enum Classes<'a> {
    Lookup(Lookup<'a>),
    /// First glyph, glyph count, one class byte per glyph.
    Array(u16, &'a [u8]),
}

#[derive(Clone, Copy, Debug)]
pub(super) struct StateTable<'a> {
    data: &'a [u8],
    extended: bool,
    n_classes: u32,
    classes: Classes<'a>,
    states: usize,
    entries: usize,
    entry_size: usize,
}

#[derive(Clone, Copy, Debug)]
pub(super) struct Entry<'a> {
    pub new_state: i32,
    pub flags: u16,
    /// The subtable's per-entry data.
    pub data: &'a [u8],
}

impl Entry<'_> {
    pub fn u16(&self, i: usize) -> u16 {
        u16_(self.data, i * 2).unwrap_or(0xFFFF)
    }
}

impl<'a> StateTable<'a> {
    /// An extended state table at the start of `data` whose entries carry `entry_data` bytes.
    pub fn extended(data: &'a [u8], entry_data: usize) -> Option<StateTable<'a>> {
        let n_classes = u32_(data, 0)?;
        let class_table = u32_(data, 4)? as usize;
        let states = u32_(data, 8)? as usize;
        let entries = u32_(data, 12)? as usize;
        if n_classes < 4 || class_table >= data.len() || states >= data.len() || entries >= data.len() {
            return None;
        }
        let classes = Classes::Lookup(Lookup::new(&data[class_table..], 2));
        Some(StateTable { data, extended: true, n_classes, classes, states, entries, entry_size: 4 + entry_data })
    }

    /// An original-format state table at the start of `data`.
    pub fn original(data: &'a [u8], entry_data: usize) -> Option<StateTable<'a>> {
        let n_classes = u16_(data, 0)? as u32;
        let class_table = u16_(data, 2)? as usize;
        let states = u16_(data, 4)? as usize;
        let entries = u16_(data, 6)? as usize;
        if n_classes < 4 || states >= data.len() || entries >= data.len() {
            return None;
        }
        let first = u16_(data, class_table)?;
        let count = u16_(data, class_table + 2)? as usize;
        let bytes = data.get(class_table + 4..)?;
        let classes = Classes::Array(first, &bytes[..count.min(bytes.len())]);
        Some(StateTable { data, extended: false, n_classes, classes, states, entries, entry_size: 4 + entry_data })
    }

    pub fn data(&self) -> &'a [u8] {
        self.data
    }

    /// The class value the class table gives `glyph`, `None` when it has none.
    fn listed_class(&self, glyph: u16, num_glyphs: u16) -> Option<u32> {
        match self.classes {
            Classes::Lookup(l) => l.get(glyph, num_glyphs),
            Classes::Array(first, bytes) => bytes.get(glyph.wrapping_sub(first) as usize).map(|&c| c as u32),
        }
    }

    pub fn class(&self, glyph: u16, num_glyphs: u16) -> u32 {
        if glyph == DELETED_GLYPH {
            return DELETED;
        }
        self.listed_class(glyph, num_glyphs).unwrap_or(OUT_OF_BOUNDS)
    }

    pub fn entry(&self, state: i32, class: u32) -> Option<Entry<'a>> {
        let class = if class >= self.n_classes { OUT_OF_BOUNDS } else { class };
        let cell = state as i64 * self.n_classes as i64 + class as i64;
        let index = if self.extended {
            u16_(self.data, usize::try_from(self.states as i64 + cell * 2).ok()?)? as usize
        } else {
            *self.data.get(usize::try_from(self.states as i64 + cell).ok()?)? as usize
        };
        let at = self.entries.checked_add(index.checked_mul(self.entry_size)?)?;
        let e = self.data.get(at..at.checked_add(self.entry_size)?)?;
        let raw = u16_(e, 0)?;
        let new_state = if self.extended { raw as i32 } else { (raw as i32 - self.states as i32) / self.n_classes as i32 };
        Some(Entry { new_state, flags: u16_(e, 2)?, data: &e[4..] })
    }

    /// Whether a machine can do anything on a run of these glyphs: some glyph's class leaves the
    /// start state, or `acts` on its entry there (an action, or the start of one). Glyphs
    /// outside the class table and class values past the class count never count; with more
    /// classes than the filter holds, every listed glyph counts.
    pub fn may_start(&self, acts: impl Fn(&Entry) -> bool, glyphs: impl Iterator<Item = u16>, num_glyphs: u16) -> bool {
        const MAX_FILTER: u32 = 512;
        let n = self.n_classes;
        let mut filter = [0u64; (MAX_FILTER / 64) as usize];
        if n <= MAX_FILTER {
            for c in 0..n {
                let Some(e) = self.entry(0, c) else { continue };
                if e.new_state != 0 || acts(&e) {
                    filter[(c / 64) as usize] |= 1 << (c % 64);
                }
            }
        }
        let has = |c: u32| c < n.min(MAX_FILTER) && filter[(c / 64) as usize] >> (c % 64) & 1 != 0;
        let mut glyphs = glyphs;
        glyphs.any(|g| {
            if g == DELETED_GLYPH {
                return has(DELETED);
            }
            match self.listed_class(g, num_glyphs) {
                Some(c) if n > MAX_FILTER => self.extended || c != OUT_OF_BOUNDS,
                Some(c) => has(c),
                None => false,
            }
        })
    }
}

/// A subtable's actions on the run.
pub(super) trait Machine {
    fn transition(&mut self, run: &mut Run, e: &Entry);
}

/// Subtable flags for a range of clusters (from the feature settings there).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(super) struct RangeFlags {
    pub flags: u32,
    pub first: u32,
    pub last: u32,
}

/// The run a machine works on: the buffer (in processing order), the current glyph, the
/// operations left (a "don't advance" entry or an inserted glyph spends one; when none are left
/// the machine always advances), and the glyphs seen so far when a table tracks them.
pub(super) struct Run<'r> {
    pub buf: &'r mut Buffer,
    pub idx: usize,
    pub ops: &'r mut u64,
    pub num_glyphs: u16,
    pub seen: Option<&'r mut Seen>,
}

/// Every glyph a run has held since a table started on it. Subtables are skipped when none of
/// these can start them (with fewer than four glyphs, the glyphs held now decide instead).
#[derive(Debug)]
pub(super) struct Seen {
    bits: Vec<u64>,
    pub glyphs: Vec<u16>,
}

impl Seen {
    pub fn new(glyphs: impl Iterator<Item = u16>) -> Seen {
        let mut s = Seen { bits: vec![0; 1024], glyphs: Vec::new() };
        glyphs.for_each(|g| s.add(g));
        s
    }

    pub fn add(&mut self, g: u16) {
        let (w, b) = (g as usize / 64, g % 64);
        if self.bits[w] >> b & 1 == 0 {
            self.bits[w] |= 1 << b;
            self.glyphs.push(g);
        }
    }
}

impl Run<'_> {
    pub fn spend(&mut self, n: u64) -> bool {
        if *self.ops < n {
            *self.ops = 0;
            return false;
        }
        *self.ops -= n;
        true
    }
}

/// Runs `st` over the run. With more than one range, a glyph whose range doesn't enable
/// `sub_flags` is passed over and the machine restarts in state 0.
pub(super) fn drive<M: Machine>(st: &StateTable, run: &mut Run, ranges: &[RangeFlags], sub_flags: u32, m: &mut M) {
    run.idx = 0;
    let mut state = 0i32;
    let mut range = 0usize;
    loop {
        let len = run.buf.info.len();
        let class = if run.idx < len { st.class(run.buf.info[run.idx].glyph, run.num_glyphs) } else { END_OF_TEXT };
        let Some(e) = st.entry(state, class) else { return };
        if ranges.len() > 1 {
            if run.idx < len {
                let c = run.buf.info[run.idx].cluster;
                while range > 0 && c < ranges[range].first {
                    range -= 1;
                }
                while range + 1 < ranges.len() && c > ranges[range].last {
                    range += 1;
                }
            }
            if ranges[range].flags & sub_flags == 0 {
                if run.idx >= len {
                    return;
                }
                state = 0;
                run.idx += 1;
                continue;
            }
        }
        m.transition(run, &e);
        state = e.new_state;
        if run.idx >= run.buf.info.len() {
            return;
        }
        if e.flags & DONT_ADVANCE == 0 || !run.spend(1) {
            run.idx += 1;
        }
    }
}
