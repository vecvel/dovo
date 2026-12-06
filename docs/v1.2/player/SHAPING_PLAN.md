# Text shaping: speed plan

Status: plan for the font lane (2026-12-06). Covers `packages/dovo_engine/core/font/src/shape`.
Written by the planning session; built by the font lane.

Owner's ask: faster than the platform's shaper (CoreText) **and** faster than the reference
open-source shaper, with the output unchanged.

## 1. Where we are

- Output: glyph ids and positions equal to the reference shaper on about 20 500 runs (Latin,
  Arabic, Hebrew, Devanagari, Bengali, Tamil, Thai, CJK, emoji; OpenType and Apple tables).
- Speed: faster than CoreText; 1.5–2× slower than the reference shaper (Inter 4.0 ms, a Nastaliq
  font about 24 ms on the bench text).
- Already in: cached plans, per-lookup digests and exact start-glyph bit sets, class caches in
  context rules, early rejection by the next glyph.

The shaper so far follows the same design as the reference, so it can come close but not pass.
Passing needs work the reference doesn't do: compile the font's rules once into the form the
machine reads fastest, and skip the general machine where the text doesn't need it.

## 2. Targets

Per font and script on the bench text, plan warm, median of five, the reference and CoreText
measured in the same run (interleaved, so a busy machine skews both alike):

| Gate | Target |
|---|---|
| Shaping time, every row | at or under the reference's; any row above it listed with its cause |
| Latin and other simple text | at most 0.6× the reference's time |
| Heavy contextual fonts (Nastaliq, Indic) | at or under the reference's time |
| Plan build | at or under the reference's plan build; lazily compiled parts counted on first use |
| Memory per plan | 1 MB budget for compiled tables; least used parts stay in font order |
| Allocations per run, warm | none |
| Output | still equal to the reference on every run; fast paths equal to the general path |

## 3. Design, in the order of expected gain

### 3.1 Measure by stage (first)

Timers and instruction counts per stage: characters and normalisation, each GSUB lookup type,
GPOS, buffer edits, plan build. A table per bench font of where our time goes; the steps below
are reordered by it. No step lands without its before/after row.

### 3.2 Compiled plan

Font tables are big-endian and laid out for size. At plan build (lazily, per lookup, on first
use, inside the memory budget) each lookup the plan runs is compiled into flat native arrays:

- offsets resolved and every range checked **once**; matching then reads without byte swaps or
  checks that can fail (AGENTS.md: validate at parse time, plain inner loops);
- coverage as a dense glyph→index array when the glyph range is small or the lookup is hot,
  otherwise a sorted native array searched without branches;
- class definitions as dense glyph→class arrays;
- pair positioning by class as a direct matrix; by glyph as per-first-glyph sorted arrays;
- anchors and value records decoded; variation deltas skipped entirely when the font has none or
  the coordinates are default.

### 3.3 Glyph→lookups index

For each stage, a table from glyph to the set of lookups that can start at it (glyphs with the
same set share one entry). The buffer keeps the union for its glyphs and updates it on every
substitution. A stage then visits only the lookups in the union, in order: lookups that can't
fire are never tested at all.

### 3.4 Buffer

- Structure of arrays: glyph ids contiguous, so unions, digests and skips are vector loops.
- "Skippable under this lookup's flags" is a bit per glyph, cached by (flags, mark set) since
  the same flags repeat across lookups; skipping becomes a bit scan.
- One scratch per thread, reused; `shape_into` writes into the caller's buffer.

### 3.5 Characters

One two-stage table gives a character's script, category, combining class, joining type and
syllable class in a single read, with a flag for "nothing to normalise". ASCII skips the table.

### 3.6 Simple-run path

When every character of a run is simple (one script, left to right, no marks or joiners) and the
run's lookup union holds only single and ligature substitutions and pair kerning, the run is
shaped by a dedicated loop: characters to glyphs through a dense table, ligatures through a small
trie, kerning through the class matrix. Anything else in the run returns it to the general path.
A test shapes the whole corpus both ways and compares.

### 3.7 Contextual rules

- Class-based chain rules of one rule set are compiled into a trie over classes, so shared
  beginnings are matched once.
- Coverage-based chain rules keep per-position bit sets (as now) on the compiled arrays.
- The Indic syllable machine runs as a table-driven automaton over a dense class array.

### 3.8 Kernels

Vector loops (NEON, scalar twins, equal by test) for the buffer's union, digest, ASCII scan and
skip bits. Shaping is integer arithmetic throughout, so results are the same on every chip.

### 3.9 Word cache (in `layout`, later)

Shaped words kept by (plan, text) in a bounded cache. Real documents repeat words, so this is
the largest saving in practice, but it is reported apart and never counted towards the gates
above.

## 4. Phases

| Phase | Work | Exit gate |
|---|---|---|
| **S0** | Bench with per-stage timers; the reference and CoreText interleaved; the stage table | Baseline table; nothing else changes |
| **S1** | Compiled plan (3.2) and the glyph→lookups index (3.3) | Output equal; every row faster than before; plan build and memory gates |
| **S2** | Buffer (3.4), characters (3.5), kernels (3.8) | No allocation warm; Latin at or under the reference |
| **S3** | Simple-run path (3.6) | Latin at most 0.6× the reference; both paths equal on the corpus |
| **S4** | Contextual rules (3.7) | Nastaliq and Indic at or under the reference |
| **S5** | The iPhone: measure, tune table sizes for its caches | Every gate of §2 on the Mac and the iPhone |

Each phase lands on its own (v1.2-wip, then main) with its table in ENGINE_TODO.

## 5. Proof

- The 20 500-run comparison with the reference after every phase; the CoreText comparison with
  every difference explained.
- Fuzz: `font_shape` and `font_aat` stay; `font_plan` for the compiled tables (unchecked reads
  live only in small accessors over data the compiler of the plan validated). Ten minutes each
  with sanitizers before a phase lands.
- Determinism: same output for any thread, plan age and cache state.

## 6. What this plan doesn't promise

The reference shaper has been tuned for many years. Passing it on simple text is the
expectation; on the heaviest contextual fonts the aim is level or better, shown by the table,
not promised ahead of it.
