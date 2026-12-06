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
use super::compiled::{Collected, GlyphIndex, Values};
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
pub(super) struct Entry {
    pub new_state: i32,
    pub flags: u16,
    /// The subtable's per-entry data: up to two 16-bit values (0xFFFF for a missing one).
    data: [u16; 2],
}

impl Entry {
    pub fn u16(&self, i: usize) -> u16 {
        self.data.get(i).copied().unwrap_or(0xFFFF)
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

    pub fn entry(&self, state: i32, class: u32) -> Option<Entry> {
        self.entry_at(self.cell(state, class)?)
    }

    /// The index of the entry for `state` and `class`.
    fn cell(&self, state: i32, class: u32) -> Option<usize> {
        let class = if class >= self.n_classes { OUT_OF_BOUNDS } else { class };
        let cell = state as i64 * self.n_classes as i64 + class as i64;
        Some(if self.extended {
            u16_(self.data, usize::try_from(self.states as i64 + cell * 2).ok()?)? as usize
        } else {
            *self.data.get(usize::try_from(self.states as i64 + cell).ok()?)? as usize
        })
    }

    fn entry_at(&self, index: usize) -> Option<Entry> {
        let at = self.entries.checked_add(index.checked_mul(self.entry_size)?)?;
        let e = self.data.get(at..at.checked_add(self.entry_size)?)?;
        let raw = u16_(e, 0)?;
        let new_state = if self.extended { raw as i32 } else { (raw as i32 - self.states as i32) / self.n_classes as i32 };
        Some(Entry { new_state, flags: u16_(e, 2)?, data: [u16_(e, 4).unwrap_or(0xFFFF), u16_(e, 6).unwrap_or(0xFFFF)] })
    }

    /// The classes that start a machine: their entry in the start state leaves it or `acts`
    /// (an action, or the start of one). Empty with more classes than the filter holds.
    fn start_classes(&self, acts: impl Fn(&Entry) -> bool) -> impl Fn(u32) -> bool {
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
        move |c: u32| c < n.min(MAX_FILTER) && filter[(c / 64) as usize] >> (c % 64) & 1 != 0
    }

    /// Whether a machine can do anything on a run of these glyphs: some glyph's class starts it
    /// (`start_classes`). Glyphs outside the class table and class values past the class count
    /// never count; with more classes than the filter holds, every listed glyph counts.
    pub fn may_start(&self, acts: impl Fn(&Entry) -> bool, glyphs: impl Iterator<Item = u16>, num_glyphs: u16) -> bool {
        let n = self.n_classes;
        let has = self.start_classes(acts);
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

/// Class tables of more classes than this don't compile (a class takes a byte).
const MAX_COMPILED: u32 = 256;
/// `may_start` filters this many classes.
const MAX_FILTER: u32 = 512;

impl<'a> StateTable<'a> {
    /// The class lookup when the classes can compile.
    pub fn class_lookup(&self) -> Option<Lookup<'a>> {
        match self.classes {
            Classes::Lookup(l) if self.n_classes <= MAX_COMPILED => Some(l),
            _ => None,
        }
    }

    /// Compiles the table within `budget`: the classes over `index` from the class lookup's
    /// `entries`, marking the glyphs whose class starts the machine (`acts`, see `may_start`),
    /// and the states when they fit too, with the classes whose entry in some state is
    /// `actionable` (changes the run). `None` when the classes don't fit.
    pub fn compile(
        &self,
        index: &GlyphIndex,
        entries: &[(u16, u32)],
        acts: impl Fn(&Entry) -> bool,
        actionable: impl Fn(&Entry) -> bool,
        budget: &mut usize,
    ) -> Option<CompiledTable> {
        if !Collected::afford(budget, Values::<u8>::cost(index.len())) {
            return None;
        }
        let n = self.n_classes;
        let starts = self.start_classes(acts);
        let classes = Values::new(index, entries, OUT_OF_BOUNDS as u8, |c| (if c < n { c as u8 } else { OUT_OF_BOUNDS as u8 }, starts(c)));
        let (states, completers) = match self.decode(budget, actionable) {
            Some((s, c)) => (Some(s), c),
            None => (None, None),
        };
        Some(CompiledTable { classes, states, completers })
    }

    /// The states reachable from the start state, decoded within `budget` (extended tables),
    /// and the classes that complete an action: whose entry in a reachable state is
    /// `actionable`. No completers when the end of text or a glyph outside the class table can
    /// complete one (only glyphs of the run count).
    fn decode(&self, budget: &mut usize, actionable: impl Fn(&Entry) -> bool) -> Option<(States, Option<Completers>)> {
        if !self.extended {
            return None;
        }
        let n = self.n_classes as usize;
        let cost = |states: usize, entries: usize| states * n * 2 + entries * size_of::<Entry>();
        // Entry index to slot; states found (queued or decoded).
        let mut slots: Vec<u16> = Vec::new();
        let mut entries: Vec<Entry> = Vec::new();
        let mut cells: Vec<u16> = Vec::new();
        let mut found = vec![true];
        let mut queue = vec![0usize];
        let mut completers = Some([0u64; 4]);
        while let Some(state) = queue.pop() {
            if cells.len() < (state + 1) * n {
                cells.resize((state + 1) * n, NO_ENTRY);
            }
            let row = self.data.get(self.states + state * n * 2..self.states + (state + 1) * n * 2);
            for class in 0..n {
                let index = match row {
                    Some(r) => u16::from_be_bytes([r[class * 2], r[class * 2 + 1]]) as usize,
                    None => match self.cell(state as i32, class as u32) {
                        Some(i) => i,
                        None => continue,
                    },
                };
                if index >= slots.len() {
                    slots.resize(index + 1, NO_ENTRY);
                }
                if slots[index] == NO_ENTRY {
                    let Some(e) = self.entry_at(index) else { continue };
                    if entries.len() + 1 >= NO_ENTRY as usize {
                        return None;
                    }
                    slots[index] = entries.len() as u16;
                    entries.push(e);
                    let next = e.new_state as usize;
                    if next >= found.len() {
                        if cost(next + 1, entries.len()) > *budget {
                            return None;
                        }
                        found.resize(next + 1, false);
                    }
                    if !found[next] {
                        found[next] = true;
                        queue.push(next);
                    }
                }
                let slot = slots[index];
                cells[state * n + class] = slot;
                if let Some(c) = completers.as_mut()
                    && actionable(&entries[slot as usize])
                {
                    if class as u32 == END_OF_TEXT || class as u32 == OUT_OF_BOUNDS {
                        completers = None;
                    } else {
                        c[class / 64] |= 1 << (class % 64);
                    }
                }
            }
        }
        if !Collected::afford(budget, cost(found.len(), entries.len())) {
            return None;
        }
        cells.resize(found.len() * n, NO_ENTRY);
        Some((States { n_classes: n, cells: cells.into_boxed_slice(), entries: entries.into_boxed_slice() }, completers))
    }
}

/// A bit per class (of at most 256).
type Completers = [u64; 4];

/// No entry: the table has none there (the machine stops).
const NO_ENTRY: u16 = u16::MAX;

/// A state table's reachable states decoded: per state and class the slot of the entry.
#[derive(Clone, Debug)]
pub(super) struct States {
    n_classes: usize,
    cells: Box<[u16]>,
    entries: Box<[Entry]>,
}

impl States {
    #[inline(always)]
    fn entry(&self, state: i32, class: u32) -> Option<Entry> {
        let class = if class as usize >= self.n_classes { OUT_OF_BOUNDS as usize } else { class as usize };
        let slot = *self.cells.get(state as usize * self.n_classes + class)?;
        self.entries.get(slot as usize).copied()
    }
}

/// A compiled state table.
#[derive(Clone, Debug)]
pub(super) struct CompiledTable {
    classes: Values<u8>,
    states: Option<States>,
    /// The classes that complete an action, when only they can.
    completers: Option<Completers>,
}

/// A state table's compiled form with the glyph index it uses.
#[derive(Clone, Copy)]
pub(super) struct Fast<'c> {
    pub index: &'c GlyphIndex,
    pub table: &'c CompiledTable,
}

impl Fast<'_> {
    #[inline(always)]
    fn class(&self, st: &StateTable, glyph: u16, num_glyphs: u16) -> u32 {
        match self.index.get(glyph) {
            Some(k) => self.table.classes.value(k) as u32,
            None => st.class(glyph, num_glyphs),
        }
    }

    #[inline(always)]
    fn entry(&self, st: &StateTable, state: i32, class: u32) -> Option<Entry> {
        match &self.table.states {
            Some(s) => s.entry(state, class),
            None => st.entry(state, class),
        }
    }

    /// `st.may_start` from the compiled marks, and some glyph completes an action.
    pub fn may_act(&self, st: &StateTable, acts: impl Fn(&Entry) -> bool + Copy, glyphs: impl Iterator<Item = u16> + Clone, num_glyphs: u16) -> bool {
        let mut starts = glyphs.clone();
        let started = starts.any(|g| match self.index.get(g) {
            Some(k) => self.table.classes.marked(k),
            None => st.may_start(acts, std::iter::once(g), num_glyphs),
        });
        let Some(completers) = self.table.completers else { return started };
        let mut glyphs = glyphs;
        started
            && glyphs.any(|g| {
                let c = self.class(st, g, num_glyphs) as usize;
                c < st.n_classes as usize && completers[c / 64] >> (c % 64) & 1 != 0
            })
    }
}

/// A subtable's actions on the run.
pub(super) trait Machine {
    fn transition(&mut self, run: &mut Run, e: &Entry);

    /// Whether `transition` does nothing on this entry, whatever the machine's state.
    fn idle(&self, e: &Entry) -> bool;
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
pub(super) fn drive<M: Machine>(st: &StateTable, fast: Option<Fast>, run: &mut Run, ranges: &[RangeFlags], sub_flags: u32, m: &mut M) {
    run.idx = 0;
    let mut state = 0i32;
    let mut range = 0usize;
    loop {
        let len = run.buf.info.len();
        let class = match (run.buf.info.get(run.idx), fast) {
            (Some(g), Some(f)) => f.class(st, g.glyph, run.num_glyphs),
            (Some(g), None) => st.class(g.glyph, run.num_glyphs),
            (None, _) => END_OF_TEXT,
        };
        let entry = match fast {
            Some(f) => f.entry(st, state, class),
            None => st.entry(state, class),
        };
        let Some(e) = entry else { return };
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
        } else if run.idx < len && e.flags & DONT_ADVANCE == 0 && m.idle(&e) {
            state = e.new_state;
            run.idx += 1;
            continue;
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
