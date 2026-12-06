# Core fuzzing

libFuzzer targets (cargo-fuzz) for every container reader and every audio and video decoder in the
core (`../av`, with `../base`), the still-picture readers and writers (`../image`), the vector drawing
engine (`../draw`), the font readers, shaper, subsetter and catalog (`../font`), the PDF object layer
(`../pdf`), and the deflate codec and the Brotli decoder. This is its own cargo workspace: the core's stable `cargo build` /
`cargo test` never build it. Running needs the nightly toolchain and cargo-fuzz:

    rustup toolchain install nightly
    cargo install cargo-fuzz

## Targets

- `reader_*`: one per reader (`containers::open` for each container, the elementary dispatcher, and
  each elementary reader on its own). Each input is a file; for `reader_elementary*` the first byte
  picks the file extension the readers sniff with. The driver reads all packets, seeks across the
  duration, and calls the keyframe index, track filter, cue and scan queries the reader offers.
- `audio_*`, `video_*`: one per decoder. Inputs are structured (`src/lib.rs`): a header picks the
  codec variant and the track fields (rate, channels, size, codec configuration), then a stream of
  operations: packets, drain/flush, reset, timing queries. Decoded audio must be whole frames with
  one speaker per channel; decoded pictures must hold `height` rows of `stride` samples per plane.
- `image_png`, `image_gif`, `image_jpeg`: each input is a file, read whole, in bands and (PNG with
  its APNG frames, GIF) frame by frame, within small limits (8192 a side, 2 MP, 32 MB), so a size
  past them must be refused before anything is allocated. Every plane must hold the rows its
  format says; an undamaged file's bands must be the whole picture's rows. Small undamaged pictures
  are written back out: PNG must read back the same samples, JPEG (settings from the input's last
  byte) the same size and channels, without the location. JPEG inputs are at most 64 KB (seeds
  and runs), as every byte is decoded three ways.
- `image_bmp`: each input is a file, read whole and in bands (the same limits); small undamaged
  pictures are written back at the depth the input's last byte picks and must read back with the
  same pixels.
- `image_ico`: each input is a file; every entry (up to 16) is read as RGBA; small undamaged ones
  are written back (DIB or PNG entries, the input's length picks) and must read back the same.
- `image_tiff`: each input is a file; up to 8 pages are read, the main page also in bands (which
  must match); small undamaged pages are written back (one or two pages, the compression and
  predictor the input's last byte picks) and must read back the same, the ICC profile kept.
- `image_webp`: each input is a file, read whole, in bands and frame by frame (up to 48 frames,
  the same limits); the bands must be the whole picture's rows with the same damage, every canvas
  must hold the rows its format says and frames' end times must add up. An undamaged file's still
  must be its first frame (the same colours) with the same metadata.
- `image_metadata`: the first byte picks EXIF, XMP, ICC or all three; stripping the location must
  leave no GPS directory and keep the orientation, and setting the orientation must stick.
- `image_ops`, `image_pipeline`, `image_icc`, `image_animation` (`src/ops.rs`): structured inputs.
  `image_ops` runs up to 8 whole-picture operations on a small picture of any packed layout and
  depth: resizes (also fed in bands, which must give the same rows), orientations, quarter turns
  and flips (undone exactly), crops and splits (the picture's own samples), warps and turns,
  `.cube` looks, profile conversions, quantising, compositing, shapes, blurs and shadows.
  `image_pipeline` runs a chain of up to 6 operations of every kind from the picture, from a PNG
  of it and with its tiles in a scratch folder (all three the same picture, the size the chain
  says), previews it (one at least as large as the export is the export), cancels it and runs it
  from a damaged file. `image_icc` parses a profile, converts with it both ways and checks a
  display profile written back converts the same. `image_animation` writes up to 6 frames as an
  animated PNG (read back exactly) and a GIF (the frames that change something, delays adding up,
  exact when a frame has few colours).
- `image_recipe` (`src/recipe.rs`): an input is a recipe's records (the header is added). A
  recipe that reads is previewed and, with an output, run over three small inputs (a turned camera
  JPEG, a three-frame GIF, an RGBA PNG) with a platform that finds subjects and sets text; saved
  files must read back whole, previews keep to the limits, and a cancelled run stops.
- `draw_path`, `draw_canvas` (`src/draw.rs`): the vector drawing engine (`../draw`). `draw_path`
  builds a path of any verbs (huge, tiny and non-finite coordinates included), a transform
  (singular ones included) and a stroke (any width, caps, joins, miter limit and dashes); the
  outline of a finite path must be finite and coverage must stay within 0..1 and match filled
  whole and in bands. `draw_canvas` draws up to 24 operations (fills, strokes, nested clips,
  groups, soft masks, gradients, every blend mode) on the whole page and band by band: pixels
  must be finite and premultiplied, and every band must equal the same rows of the page.
- `compress_inflate`: the first byte picks the framing (raw or zlib) and an output limit; the
  stream is decoded in one call and in pieces (input split in two, output read in chunks). Neither
  may go past its limit, and the two must agree on valid raw streams.
- `compress_deflate`: the first byte picks the level (0 to 12) and how the rest is split; the rest
  is compressed raw, zlib and in pieces, and must inflate back unchanged (trailer checked).
- `compress_brotli`: each input is a Brotli stream, decoded whole with a 1 MB output limit, which
  it may not pass; a stream that decodes must give the same bytes when decoded again.
- `font_sfnt`, `font_woff2` (`src/font.rs`): each input is a font file (TrueType, OpenType, a
  collection, WOFF or WOFF 2.0; the two differ in their seeds). Up to 4 faces: metrics, names, cmap,
  kerning and up to 256 glyphs' outlines and metrics, at the default and, for a variable face, at
  every axis's ends; every coordinate must be finite. A subset of the first glyphs must read back
  with the same outlines, with its PDF width arrays and ToUnicode map.
- `font_cff`, `font_type1`: a bare CFF or CFF2 font (the first byte picks) or a Type 1 font (PFA,
  PFB or hex): names, encodings and up to 256 outlines and widths; a CFF subset must read back.
- `font_shape`: a 16-bit length, a font of that length, an options byte (script, direction,
  features) and UTF-8 text; every cluster must be a character boundary and every advance finite.
- `font_aat`: an options byte (as `font_shape`), a table count, that many Apple tables (a kind byte
  picking `morx`, `kerx`, `kern`, `trak`, `ankr` or `feat`, a 16-bit length, the table) added to a
  small TrueType font with a `STAT` table, then UTF-8 text, shaped at 12 points with the checks of
  `font_shape`.
- `font_catalog`: a font catalog's text; one that reads must write back to the same catalog, and
  every name in it is matched against it.
- `pdf_parser` (`src/pdf.rs`): PDF syntax. Every token is lexed (each must move forward) and
  objects are parsed one after another; each written out must parse back and write the same
  bytes. Indirect objects are read at up to 64 `obj` keywords, with the stream length repair.
- `pdf_xref`: a file, opened as the platform layers do (cross-reference read, or rebuilt by the
  repair scan): every page, object and stream (16 MB a stream), the information, outline,
  embedded files and XMP; the repair scan also runs on its own.
- `pdf_filters`: the first byte picks a filter or a chain of two (Flate, LZW, ASCIIHex, ASCII85,
  RunLength, a picture coding passed through), the next three a predictor, colours, depth and
  columns; the rest decodes within a 1 MB limit it may not pass. Flate also encodes the rest,
  which must decode back unchanged.
- `pdf_crypt`: the first byte's low bit picks a file, opened with no password, `user` and
  `owner` and read whole, or a structured AES-256 handler (two passwords, permissions, a seed)
  that must open with either password, refuse a wrong one and decrypt what it encrypts.
- `pdf_write`: a file and an operations byte: a page edit, then an incremental save (the original
  must be its prefix and it must reopen) and a full save with the options the byte picks (object
  and cross-reference streams, compression, AES-256), which must reopen without repair and show
  the same pages.
- `kernel_*`: the C SIMD kernels (`../../kernels/av`, `../../kernels/image` for `jpeg`,
  `../../kernels/draw` for `compose` and `canvas`, and `../../kernels/base` for `crc32`), one target per family: `transform` (MPEG IDCT, VC-1, WMV and X8 transforms, residual writers),
  `edge_filter` (VC-1 overlap and deblocking, WMV and X8 loop filters), `mc` (VC-1, MPEG-4, MPEG-1/2
  and WMV motion compensation), `vp9_itx`, `vp9_filter` (loop filter, sub-pixel and scaled
  prediction, averaging), `audio` (DTS synthesis and LFE, TrueHD filters), `jpeg` (inverse and
  forward DCT, the reduced inverse DCT, quantising, nonzero masks, colour conversion both ways,
  2:1 upsampling), `compose` (source-over of 8-bit pixels), `canvas` (the canvas's single-precision solid fills and its 8-bit conversion) and `crc32`. Each input is
  a series of kernel calls; every call runs the kernel and its plain Rust twin (`src/kernels/`,
  written from the specifications) on the same arguments and buffers, and any difference in what
  they write fails. Arguments stay in the ranges the decoders pass; each buffer is its own
  allocation holding exactly the samples the kernel may touch, so the sanitizers catch any access
  past them.

Every target fails on a panic (overflow checks are on), an address- or undefined-behaviour-
sanitizer report (in the Rust code and in the C kernels), an input that takes over 30 s
(sanitized build), or memory over 2 GB resident / 512 MB in one allocation.

The C kernels are sanitized when built by a clang of the same LLVM major version as nightly Rust
(`rustc +nightly -vV`): Apple's clang links its own sanitizer runtime, which clashes with Rust's.
`run-all.sh` finds Homebrew's `llvm@<major>` or `llvm` (or `$SANITIZER_CLANG`) and builds with

    CC=<that clang> DOVO_KERNEL_CFLAGS="-g -fsanitize=address,undefined \
        -fno-sanitize-recover=undefined -fsanitize=fuzzer-no-link" cargo +nightly fuzz build ...

so every target, not only `kernel_*`, runs sanitized C. With `-p` it builds the kernels' plain C
paths (`-U__aarch64__`, into `target/plain-c`), the code other CPUs run.

Adding a reader or decoder: add it to `READER_TARGETS` or `DECODER_TARGETS` in `src/lib.rs` (a
still-picture format: `IMAGE_TARGETS` in `src/image.rs`; a drawing check: `DRAW_TARGETS` in
`src/draw.rs`; a font parser: `FONT_TARGETS` in `src/font.rs`; a PDF part: `PDF_TARGETS` in
`src/pdf.rs`; a kernel: `KERNEL_TARGETS` in
`src/kernels/mod.rs` with its twin), then run `./gen-targets.sh` to
write its `fuzz_targets/` file and `Cargo.toml` entry.

## Running

    ./seed-corpus.sh                 # once: seeds from ~/Desktop/vecvel/dovo-test-media into corpus/
    ./run-all.sh                     # every target, 60 s each, 2 at a time
    ./run-all.sh -t 600 -j 4 video_vp9 reader_mp4
    ./run-all.sh -p -t 600 kernel_transform kernel_mc   # the kernels' plain C paths
    cargo +nightly fuzz run -O --debug-assertions reader_mp4 corpus/reader_mp4 seeds/reader_mp4

`run-all.sh` prints one line per target and exits non-zero when any failed; inputs that failed
are in `artifacts/<target>/`, logs in `logs/`. Reproduce and minimise one with

    cargo +nightly fuzz run -O --debug-assertions <target> artifacts/<target>/<file>
    cargo +nightly fuzz tmin -O --debug-assertions <target> artifacts/<target>/<file>

then add the minimised bytes as a regression test next to the fix in the core. A kernel
finding's input goes into `seeds/kernel_<family>/` instead: `cargo test --no-default-features`
here replays those seeds (without sanitizers), and every fuzz run starts from them.

## Seeds

- `seeds/` (committed): our own synthesized inputs (WAV/AIFF/AU/DSF/DFF/AMR/TTA/WavPack files and
  RealAudio/DTS-UHD/WMA Voice/Opus configurations), written by
  `cargo run --release --no-default-features --example make_seeds -- synth seeds`.
- `seeds/video_cineform` (committed): one- and two-frame CineForm samples of every layout (YUV
  4:2:2 progressive, interlaced, two-frame groups, flat frames; RGB, RGBA, Bayer), encoded from our
  own synthetic pictures with the codec's reference encoder (the tool in
  `~/Desktop/vecvel/dovo-test-media/tools/cineform-build`), turned into seeds by
  `make_seeds media <clips> <out>`.
- `seeds/audio_atrac3` and the RIFF / RealMedia / OMA files in `seeds/reader_pcm_files`,
  `reader_real_media`, `reader_oma` and `reader_elementary` (committed): a few frames each of real
  ATRAC3 (mono, stereo and joint stereo, 52-146 kbps) encoded from synthetic signals with an open
  encoder (the scripts in `~/Desktop/vecvel/dovo-test-media/tools`), turned into seeds by
  `make_seeds media ~/Desktop/vecvel/dovo-test-media/atrac3/seeds <out>`. `audio_atrac3` covers
  both configurations the decoder takes: the RealAudio header and the WAVE format 0x0270.
- `seeds/image_*`, `seeds/compress_*` (committed): small pictures from our own PNG and JPEG
  writers (each layout and mode), a hand-made two-colour GIF, their metadata blocks, the standard
  colour profiles, noise for the structured targets, and deflate inputs and streams from the
  synthesized files, written by `make_seeds synth`.
  `cargo test --no-default-features` replays them and checks the pictures read undamaged.
- `seeds/compress_brotli` (committed): Brotli streams of our own text, samples and noise at several
  qualities and windows, copies of streams in `../base/tests/data/brotli` (made with the reference
  encoder; we have no Brotli encoder of our own).
- `seeds/font_*` (committed): our own synthesized fonts (TrueType, variable TrueType, WOFF, WOFF 2.0
  with null transforms, collections, bare CFF, Type 1 as PFA and PFB), shaping inputs and catalogs,
  and for `font_aat` synthesized tables: every `morx` subtable type, `kerx` formats 0, 1, 2, 4
  (coordinates and `ankr` anchors) and 6, cross-stream pairs, Apple `kern` formats 0 to 3, `trak`
  and `feat`; written by `make_seeds synth`.
- `seeds/pdf_*` (committed): documents from our own PDF writer (a classic table; object and
  cross-reference streams; AES-256 with and without a user password; an incremental update), their
  streams for `pdf_filters` and a structured `pdf_crypt` input, written by `make_seeds synth`.
- `seeds/kernel_*` (committed): inputs of fixed kernel findings.
- `corpus/` (local, ignored): derived from third-party test media by `seed-corpus.sh`; never
  commit it.
