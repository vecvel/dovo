# The page model and the content interpreter: design

Status: design for the pdf lane (2026-12-06), foundation part 4 of ENGINE_TODO §3E. Written by the
planning session; built by the pdf lane. Covers a new crate `core/page` (`dovo_page`) and
`core/pdf/src/content/`.

## 1. What it is for

One description of a page that every later part reads, so none of them is written twice:

| Reader | What it needs from the model |
|---|---|
| Renderer (P5) | items in paint order with final matrices, paint, clips, groups |
| Text: copy, search, selection (P1) | every glyph with its Unicode, position and size |
| Inspectors (P1) | fonts, colour spaces, images and problems found on the page |
| Redaction and the editor (P6) | for every item, the exact bytes of the content stream that made it |
| Compare (P5) | two pages as comparable item lists |
| Word, sheets, HTML, Markdown (later) | the same model as their output, so they share the renderer, search and export to PDF |

The last row is why the model is its own crate and knows nothing about PDF.

## 2. Where we get ahead

Things the platform's PDF engine doesn't do, which this design makes possible. Each has a gate in §8.

1. **Text where copying gives garbage.** Fonts without a usable Unicode map are recovered through
   glyph names, the font's own tables and, last, by matching glyph outlines against the fonts in
   our catalog (§5.3). Every glyph says how its Unicode was found.
2. **Glyph-exact redaction and in-place text edits.** Every glyph keeps the byte range of its code
   inside the string operand, so one word can be removed or replaced and nothing else on the line
   moves (§6).
3. **Search inside scanned PDFs' hidden text layers**, and replacement text (`ActualText`), kept
   and flagged instead of dropped.
4. **Repeated content costs once.** A form or a Type 3 glyph used a hundred times is interpreted
   once and placed a hundred times (§4.4).
5. **Pages in parallel.** Thumbnails and whole-document search run on every core; the model is
   immutable and the document is shared.
6. **One interpreter, several outputs.** Text-only extraction never builds paths or touches
   images, so it runs several times faster than a full page read (§4.2).
7. **A page that has a broken part still opens.** One bad operator, font or image costs that item,
   never the page, and the page lists what was wrong.

## 3. Crates and dependencies

```
base ◄── draw      font ◄──┐
  ▲        ▲               │
  └──── page ──────────────┘      page: the model, the sink trait, the replay onto draw
          ▲
   pdf ───┘  (pdf/src/content: lexer for operators, interpreter, resources, PDF's sinks)
   layout ──► page   (later: lines, words, paragraphs, reading order over the model)
```

`draw` stays unaware of pages. `page` holds no PDF type: sources and resources are opaque ids.

## 4. The interpreter (`pdf/src/content`)

### 4.1 Shape

A loop over operators that keeps the graphics state and calls a sink. It never allocates per
operator: operands live on a small fixed stack, strings and arrays borrow from the decoded stream.

### 4.2 Sinks

```rust
pub trait Sink {
    /// What this sink wants; the interpreter skips work for the rest.
    fn wants(&self) -> Wants;            // TEXT | PATHS | IMAGES | SHADINGS | STRUCTURE | SOURCE
    fn text(&mut self, run: &TextRun<'_>);
    fn path(&mut self, path: &PathItem<'_>);
    fn image(&mut self, image: &ImageItem<'_>);
    fn shading(&mut self, shading: &ShadingItem<'_>);
    fn clip(&mut self, clip: ClipChange<'_>);
    fn group(&mut self, edge: GroupEdge<'_>);   // begin/end: transparency group, soft mask, form
    fn marked(&mut self, edge: MarkedEdge<'_>);
    fn problem(&mut self, problem: Problem);
}
```

Three sinks ship with part 4:
- `ModelBuilder` (in `page`): stores everything into a `Page` (§5).
- `TextSink`: text only. With `Wants::TEXT` the interpreter doesn't build paths, resolve colour
  spaces, or open images and shadings.
- `Replay` (in `page`): draws a stored `Page` onto `dovo_draw::Canvas`. Proof for part 4; the tuned
  renderer of P5 replaces it by recording into draw's scene (DRAW_PLAN.md §4.1).

### 4.3 Graphics state

A plain struct copied on `q` and restored on `Q` (a fixed-depth stack, deeper nesting is a
problem, not a crash). A snapshot is stored in the page's arena only when an item is emitted and
the state changed since the last one, so consecutive items share one `StateId`.

### 4.4 Resources and repeats

- A per-document `Resources` cache keyed by object reference: fonts, colour spaces, images,
  shadings, patterns, ExtGState. Thread-safe, bounded in bytes, least recently used out first.
- A form XObject is interpreted once into a sub-list and placed with a matrix (`Placed`). The same
  holds for Type 3 glyph procedures and tiling pattern cells. Recursion is cut at a fixed depth
  and on a cycle.

### 4.5 Damage

- Wrong operand count or type: the operator is skipped, a problem is recorded.
- Unknown operator: ignored inside `BX … EX`, skipped with a problem outside.
- Unbalanced `q`/`Q`, `BT`/`ET`, marked content: closed at the end of the stream.
- A missing or broken font, image or colour space: a placeholder item (text keeps its positions
  and whatever Unicode can be found) and a problem.
- Limits checked as the page is read (operators, path segments, nesting, glyphs, bytes); past a
  limit the page ends there with a problem.
- After garbage, reading resumes at the next token that is an operator.

## 5. The model (`core/page`)

### 5.1 Layout in memory

A `Page` is one arena of flat arrays, immutable once built, `Send + Sync`:

```rust
pub struct Page {
    pub items: Vec<Item>,          // paint order; 16 bytes each: kind, range into its table, state, source
    pub states: Vec<State>,        // interned graphics states
    pub runs: Vec<TextRunRec>,     // font, size, matrix, render mode, range of glyphs
    pub glyphs: Glyphs,            // structure of arrays: id, x, y, advance, text range, source range, how
    pub text: String,              // every glyph's Unicode, back to back
    pub paths: Paths,              // verbs and f32 points in user space
    pub images: Vec<ImageRec>,
    pub shadings: Vec<ShadingRec>,
    pub placed: Vec<Placed>,       // a shared sub-list (form, Type 3 glyph) with its matrix
    pub marks: Vec<Mark>,          // marked content and structure, as ranges of items
    pub problems: Vec<Problem>,
    pub sources: Vec<SourceStream>,// which stream each source range points into
}
```

- No boxes, no trees: nesting (groups, clips, marked content) is a pair of items or a range.
- Coordinates are stored as `f32` in user space with the matrix beside them; matrices are composed
  in `f64`. Items keep user space so the editor can move them without loss.
- Budget: at most 24 bytes a glyph, and a page's model at most twice the size of its decoded
  content stream.

### 5.2 Text

- Per run: font id, size, the text matrix times the page matrix, render mode (fill, stroke,
  invisible, clip), character and word spacing, horizontal scale, rise, fill and stroke paint.
- Per glyph: glyph id, origin and advance in text space, a range into `Page::text`, the byte range
  of its code in the content stream, and `how` its Unicode was found.
- Quads for selection and search hits come from the font's ascent and descent on demand; they are
  not stored.
- Reading order, words, lines and paragraphs are **not** here. They are `layout`'s, computed over
  the model.

### 5.3 Unicode, in this order

1. `ActualText` of the enclosing marked content.
2. The font's `ToUnicode` map.
3. The encoding: glyph names through the glyph list; predefined CMaps and the character
   collections' Unicode maps for CID fonts.
4. The embedded font's own character map, read backwards.
5. Recovery: the glyph's outline matched against catalog fonts by a normalised shape hash.
6. None: the glyph keeps its place with U+FFFD, flagged.

`how` records which step answered, so copy and search can say how sure they are, and the font
inspector can report the font.

### 5.4 Colour

An item keeps its source colour (colour space id and components) and gets device RGB on demand
through `image`'s colour code. Nothing is converted and thrown away: the editor writes back what
it read, and the inspector reports the real spaces.

### 5.5 Images

An image item holds the object's id, its matrix, its mask kind (stencil, soft mask, colour key),
interpolation and intent. Pixels are decoded on demand by `image` through the document's cache,
at the size the reader asks for. Inline images are copied into the arena.

## 6. Sources: the bridge to redaction and editing

- Every item has `Source { stream, start, end }`: the bytes of the operators that made it, in the
  decoded stream `Page::sources[stream]` (a page's content part or a form).
- Every glyph has the range of its code inside its string operand.
- Rules the later writer follows, proved now by tests (§8):
  - removing glyphs from a string replaces them with a position adjustment of the same advance,
    so the glyphs after them stay where they were;
  - removing a whole item removes its range and nothing else, when its state changes are not
    used by a later item; otherwise the state operators stay;
  - an item inside a form used elsewhere is edited on a copy of that form.

## 7. Phases for the lane

| Phase | Work | Exit gate |
|---|---|---|
| **A** | `page` crate (model, sink, builder); interpreter with every operator, state, resources, forms, damage handling; `TextSink`; fonts and Unicode steps 1–4; fuzz target `pdf_content` | Text gates of §8; fuzz clean |
| **B** | Colour spaces, images, shadings, patterns, Type 3, soft masks and groups in the model; `Replay` onto draw; Unicode step 5 | Picture gate; recovery gate |
| **C** | Source ranges for items and glyphs with the splice tests; pages in parallel; memory and speed tuned; problems list; the page-box follow-up | Every gate of §8 on the Mac; tables in ENGINE_TODO |

Each phase lands on its own (v1.2-wip, then main). Reading order and the P1 tools come after, on
top of this.

## 8. Gates

Measured on the test corpus against PDFKit, median of five runs on a quiet Mac.

| Gate | Target |
|---|---|
| Pages that give a model | every page PDFKit can draw, and more; count reported |
| Text equal to PDFKit's (white space normalised) | at least 99.5 % of pages; every class of difference explained |
| Text recovered where PDFKit returns none or garbage | counted and listed; at least half of such pages readable |
| Text-only extraction time per page | at most one third of PDFKit's |
| Full model time per page | at most PDFKit's time to draw the page's text and vector content |
| Memory | 24 bytes a glyph; model at most 2× the decoded content stream; resource cache within its budget |
| Replayed pages against PDFKit's bitmaps (sample, 150 dpi) | at least 40 dB PSNR; what falls below listed with its cause |
| Splice tests | a removed word leaves every other glyph's position bit-equal after re-reading; a removed item changes no other item |
| Threads | a document's pages read on 1, 2, 4 and 8 threads give equal models |
| Fuzz | `pdf_content` ten minutes clean with sanitizers; no panic, no unbounded allocation |

## 9. Not in part 4

The tuned renderer (P5), reading order and paragraphs (`layout`), the content writer (P3, P6),
annotations and forms (P4), the FFI and Dart API (with the P1 tools).
