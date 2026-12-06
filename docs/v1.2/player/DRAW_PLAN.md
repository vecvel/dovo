# Drawing engine: system-level speed plan

Status: adopted (2026-12-06; the owner left the design decisions of §8 to the planning session, which takes all three). Covers `packages/dovo_engine/core/draw`
(`dovo_draw`) and `packages/dovo_engine/kernels/draw`. The work starts when the PDF object layer
has landed (two engine lanes at a time on the 8 GB Mac) and is done by the draw lane only.

Owner's ask: beat the platform's own drawing on every measurement, and write the core the way a
system library is written: exact where it matters, integer and vector code in the hot loops, no
waste.

## 1. Targets

Busy A4 page at 150 dpi (4 000 fills, 3 000 strokes, 200 clips), median of 5 runs on a quiet
machine, CoreGraphics measured in the same run.

| | Today | CoreGraphics | Target |
|---|---|---|---|
| Mac, one thread | 34.9 ms | 27.5 ms | under 20 ms |
| Mac, all cores | 14.0 ms | — | under 8 ms |
| iOS simulator, one thread | 46.6 ms | 36.1 ms | under 27 ms |
| iOS simulator, all cores | 14.8 ms | — | under 9 ms |
| iPhone, one thread and all cores | not measured | not measured | faster than CoreGraphics on both |

Further gates:

- The 40 small oracle scenes: each at or under CoreGraphics' time (today 2 of 40; all together
  2.5×). Any scene that stays slower is listed with its cause.
- Thin strokes and hairlines (today 4–5×): at or under CoreGraphics.
- A text page (5 000 glyphs at 10–12 pt): at or under CoreGraphics from the second page on (warm
  glyph cache), and no slower than 1.3× cold.
- No heap allocation while drawing once the workspace is warm (counted in the bench).
- Peak working memory for a page: under 4 MB per thread plus the glyph cache (8 MB cap).
- A second reference on the Mac only: the fastest open-source CPU rasterizer we can build from
  source outside the repo. It generates machine code at run time, which iOS forbids, so it is a
  stretch target, not a gate.

## 2. Where the time goes today

Read from the code and the speed round's profile:

1. **Coverage.** `raster.rs` cuts every pixel row at every edge end and edge crossing into strips,
   keeps the edges ordered per strip and accumulates signed areas in `f64`. It is exact even where
   a path overlaps itself inside one pixel, and that exactness is paid on every row of every shape.
2. **Pixels.** The band (`canvas.rs`) holds premultiplied RGBA in `f32`: 16 bytes a pixel, against
   4 in the platform's. Four times the memory traffic on every fill and on the final conversion.
3. **Thin strokes.** A hairline is built into a full outline by the stroker (offsets, joins, caps)
   and then filled like any shape: the dearest way to draw the cheapest thing.
4. **Work repeated per band.** `render_rgba8` calls the page's drawing once per band, so
   transforming, flattening and stroking run again for each band (37 ms whole, 43 ms in bands on
   one thread).
5. **Fixed cost per fill.** Edge sorting, buffer growth and window set-up dominate the small
   scenes.
6. **Clips** are rows of `f32` coverage multiplied into each span.
7. **Kernels.** Three C/NEON kernels exist (`dovo_simd_canvas`); everything else is scalar Rust.
   No kernel build turns floating-point contraction off, so byte-identical output across compilers
   rests on the fuzz target, not on the build.
8. **Text.** No glyph cache: every glyph would be flattened and filled as a path each time.

## 3. Rules for this lane

1. **Two tiers, one engine.** *Fast* is the default for pages and screens. *Exact* is today's
   rasterizer and `f32` band, kept for photo edits, HDR and wide colour, and as the reference the
   fast tier is tested against. Callers pick with one `Precision` value; the `Canvas` calls stay
   the same.
2. **Integers in the hot loops.** Fixed-point geometry, integer coverage, 8-bit pixels. The same
   bytes on every chip, compiler and thread count by construction, not by testing.
3. **Do each piece of work once.** A page is recorded once into a scene; bands only rasterize and
   compose.
4. **Data laid out for the cache.** Flat arrays of plain values (structure of arrays for edges),
   indices instead of pointers, bands sized to stay in the L2 cache, 64-byte alignment for pixel
   and coverage rows.
5. **No allocation while drawing.** One `Workspace` per thread owns every buffer and is reused
   across pages; sizes are bounded by `Limits` and checked when the scene is built.
6. **Checked once, then plain loops.** Ranges and sizes are validated when the scene is built;
   inner loops have no bounds checks that can fail, no branches on data where a mask or a table
   does, no panics.
7. **Kernels are small and twinned.** Each kernel does one job in at most a screenful of C, has a
   scalar twin that is bit-identical, and a fuzz target comparing the two. `unsafe` exists only at
   the kernel boundary, each block with its reason.
8. **Numbers before and after.** Every stage has a timer; a change lands with its before/after
   table, or it doesn't land. `#[inline]`, prefetches and unrolling need a measurement to stay.
9. **Replace, then delete.** Code a phase replaces is removed in that phase (AGENTS.md cleanup).
10. **Own code.** Techniques are studied, the code is ours, no third-party names in source or
    commits (AGENTS.md).

## 4. Design

```
Canvas calls ──► Scene (once per page)
                 ├─ transform, flatten, stroke ──► fixed-point edges (structure of arrays)
                 ├─ thin strokes ──► direct edges (no stroker)
                 ├─ glyphs ──► mask cache ──► ready-made strips
                 └─ bin: edges into rows of tiles (counting sort)
                          │
        per band, on every core ▼
                 strips: integer coverage only where an edge passes
                          │        (+ solid spans between, no coverage at all)
                          ▼
                 compose: 8-bit premultiplied RGBA
                 opaque span = plain store · partial = exact integer blend
                          │
                          ▼
                 RGBA8 rows of the page
```

### 4.1 Scene (`scene.rs`)

- Records fills, strokes, clips, groups and soft masks with their bounds, in drawing order.
- Transforms, flattens and strokes once. Edges are stored in device space as 32-bit fixed point
  (start at 1/256 px; widened to 1/1024 px if the error gate in §6 needs it), top to bottom, with
  their direction, in separate arrays for x0, y0, x1, y1.
- Culls what falls outside the page, and marks commands a band can skip by their bounds.
- The band renderer takes `&Scene`: read-only, shared by all threads.

### 4.2 Binning (`bin.rs`)

- Rows of tiles 4 pixels tall. Each edge is split at tile-row boundaries and dropped into its
  rows by a counting sort: count, prefix sum, scatter. No comparison sort, no allocation.
- Within a tile row, edges are bucketed by their first tile column, so the sweep reads memory in
  order.

### 4.3 Sparse strips (`strips.rs`, fast tier)

- For each tile row, only the tiles an edge passes through get coverage: signed-area accumulation
  in 16/32-bit integers, vectorised (four rows of a tile at a time), written as 8-bit alpha.
- Between touched tiles the winding number is constant: a non-zero stretch is one solid span, a
  zero stretch is skipped. Neither touches a coverage buffer.
- Output per command and tile row: a list of strips (column, width, alpha offset) and solid spans.
- Clips are strip lists too: clipping is intersecting two sorted lists, with alpha multiplied only
  where both have a strip.
- Fill rule: nonzero and even-odd both come out of the accumulated winding.
- Known limit, stated in the tests: where two parts of one path overlap inside the same pixel,
  accumulation counts the overlap twice (clamped). The exact tier doesn't. The bound is in §6.

### 4.4 The 8-bit band (`band8.rs`)

- Premultiplied RGBA8, a band of rows sized to the L2 cache (32 rows at A4/150 dpi is 160 KB).
- Solid span, opaque colour: a plain 32-bit store, 16 pixels an instruction pair.
- Solid span, translucent colour: one constant blend per pixel, vectorised.
- Strip: source over with per-pixel alpha. Division by 255 is the exact integer form
  `(x + 128 + ((x + 128) >> 8)) >> 8`, never an approximation.
- Paint: solid; gradients through a fixed-point ramp table built once per paint; pictures through
  fixed-point nearest and bilinear samplers. A paint fills a scratch span, then one blend kernel
  runs.
- Blend modes, groups and soft masks: integer versions of the 16 modes and of group compositing.
  Until each is on the fast path (phase 5), a layer that needs one falls back to the exact tier
  **for that layer only**, never for the page.
- PDF blends in the page's colour space on 8-bit-like values, so 8 bits lose nothing visible on a
  page. Photo edits stay on the exact tier.

### 4.5 Thin strokes (`thin.rs`)

- Strokes up to about 1.5 device pixels wide skip the stroker. Each polyline becomes edges
  directly (one outline per polyline, joins by the bisector, caps as the style asks), fed to the
  binner.
- Hairlines (width 0) are the 1-pixel case of the same code.
- Dashes are cut on the flattened polyline before this step, as today.
- Gate: within 2/255 of the exact tier on the hairline and thin-stroke scenes; the design above is
  the first candidate and is replaced if it misses the gate.

### 4.6 Glyph masks (`glyphs.rs`)

- Key: font checksum, glyph, the 2×2 transform quantised, and the sub-pixel position in quarter
  pixels. Value: the glyph's strips (8-bit alpha), stored once.
- Glyphs are **always** drawn at the quantised position, cached or not, so the output never
  depends on what the cache holds.
- Bounded by bytes (8 MB), least recently used out first; one shard per thread plus a shared
  read-mostly table, no lock in the blit.
- Above about 48 px a glyph is drawn as a path (few and large; caching would waste memory).

### 4.7 Threads (`pool.rs`)

- Our own small pool on the performance cores (user-initiated priority on Apple platforms).
- Bands are handed out by an atomic counter; each worker has its workspace.
- Output bytes are the same for any band height and thread count; a test renders each bench page
  at 1, 2, 4 and 8 threads and at three band heights and compares bytes.

### 4.8 Kernels (`kernels/draw`)

| File | Jobs |
|---|---|
| `dovo_simd_strips.c` | area accumulation for a tile, running sum to 8-bit alpha |
| `dovo_simd_fill8.c` | opaque store, constant-colour blend, clear |
| `dovo_simd_blend8.c` | source over with alpha strip, with clip strip, the integer blend modes |
| `dovo_simd_paint8.c` | ramp lookup, nearest and bilinear picture sampling |
| `dovo_simd_canvas.c` | today's `f32` kernels (exact tier), kept |

All kernel builds (draw, and av and image with them) get `-ffp-contract=off`; Android and Apple
builds use the same flags. NEON first; x86 vector paths when the desktop ports need them (the
scalar twin runs meanwhile).

### 4.9 Files

```
core/draw/src/
  scene.rs    the page recorded once          band8.rs   8-bit band (fast tier)
  bin.rs      edges into tile rows            canvas.rs  f32 band (exact tier) + the public API
  strips.rs   integer coverage (fast tier)    thin.rs    thin strokes
  raster.rs   exact area (exact tier)         glyphs.rs  glyph mask cache
  pool.rs     worker threads                  path.rs, stroke.rs, paint.rs, blend.rs, blur.rs,
                                              geom.rs, picture.rs as today
```

## 5. Phases

Each phase is one round of the draw lane, lands on its own, and ends with the bench table, the
gates below and a cleanup pass.

| Phase | Work | Exit gate |
|---|---|---|
| **0 Measure** | Bench harness (`tool/draw/bench`): the pages in §7, per-stage timers, allocation counter, quiet-machine protocol. The same bench on the iPhone. `-ffp-contract=off`. | Baseline tables for Mac and iPhone; nothing else changes. |
| **1 Scene** | Record once; fixed-point edges; counting-sort binning; bands read the scene. The existing compositor still draws. | Band and thread byte-equality; banded one-thread time no worse than whole-page time. |
| **2 Strips** | Integer sparse-strip coverage as the fast tier; `Precision`; the exact tier untouched. | Error gates of §6; busy page on one thread at or under CoreGraphics. |
| **3 Band8** | 8-bit band, fill/blend/paint kernels, opaque spans, clips as strips. | Busy page under 20 ms (Mac, one thread) and under 8 ms (all cores); at least 30 of 40 small scenes at or under CoreGraphics. |
| **4 Thin + glyphs** | Thin-stroke path; glyph mask cache. | Hairline scenes at or under CoreGraphics; text page gate of §1. |
| **5 Everything fast** | Integer blend modes, groups and soft masks; fallback list empty; band size, prefetch and pool tuned on the iPhone. | Every row of §1 on Mac and iPhone; 40 of 40 or the exceptions listed with causes. |

Later, with the PDF page renderer (ENGINE_TODO §3E P5): a GPU path that takes the same strips and
composes them in Metal. Not part of this plan.

## 6. Proof

- **Exact tier as reference.** Fast against exact on every oracle scene and bench page: within
  1/255 a pixel where no two parts of a path share a pixel; within a stated bound where they do,
  with a unit test that shows the worst case and why.
- **CoreGraphics oracle.** `tool/draw/oracle.py`: 40 of 40 scenes still pass, for both tiers.
- **Determinism.** Byte-equal output across band heights, thread counts, Mac, iOS simulator and
  iPhone; the scalar and NEON kernels byte-equal under fuzz.
- **Fuzz.** `draw_path`, `draw_canvas`, `kernel_canvas` stay; new: `draw_scene` (random scenes,
  fast against exact within the bound), `kernel_draw8`, `draw_glyphs`. Ten minutes each with
  sanitizers before a phase lands.
- **Photo tools.** They stay on the exact tier; their outputs don't change (checked by the
  existing image tests).
- **Damaged input.** Non-finite coordinates, absurd sizes and counts are refused when the scene is
  built; nothing in a band can fail.

## 7. Bench pages

| Page | What it stresses |
|---|---|
| Busy A4 (today's) | everything, mixed |
| Text, 5 000 glyphs | glyph cache, small strips |
| Line drawing, 20 000 hairlines | thin strokes |
| Gradients and pictures | paint kernels |
| Transparency: groups, soft masks, blend modes | fast-path coverage of §4.4 |
| 40 small oracle scenes | fixed cost per fill |

For each: one thread, all cores, peak memory, allocations after warm-up; Mac, iOS simulator,
iPhone; CoreGraphics in the same run; the second reference on the Mac. Benches run alone (no other
lane building), five runs, median and spread reported.

## 8. Decisions for the owner

1. **Fast is the default; exact is opt-in.** Pages and screens take the fast tier, which isn't
   exact where a path overlaps itself inside one pixel. Photo edits, HDR and the tests keep exact.
2. **8-bit pixels for pages.** Photo edits and wide colour stay on `f32`.
3. **Glyphs snap to quarter-pixel positions** and share an 8 MB mask cache.

## 9. What this plan doesn't promise

Beating CoreGraphics on the full pages and on thin lines is the expectation. All 40 small scenes
is the aim, not a promise: a few tiny scenes may end level. Matching a renderer that generates
machine code at run time is a stretch target on the Mac.
