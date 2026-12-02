# dovo_core fuzzing

libFuzzer targets (cargo-fuzz) for every container reader and every audio and video decoder in
`dovo_core`. This is its own cargo workspace: the core's stable `cargo build` / `cargo test` never
build it. Running needs the nightly toolchain and cargo-fuzz:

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

Every target fails on a panic (overflow checks are on), an address-sanitizer report, an input that
takes over 30 s (sanitized build), or memory over 2 GB resident / 512 MB in one allocation.

Adding a reader or decoder: add it to `READER_TARGETS` or `DECODER_TARGETS` in `src/lib.rs`, then
run `./gen-targets.sh` to write its `fuzz_targets/` file and `Cargo.toml` entry.

## Running

    ./seed-corpus.sh                 # once: seeds from ~/Desktop/vecvel/dovo-test-media into corpus/
    ./run-all.sh                     # every target, 60 s each, 2 at a time
    ./run-all.sh -t 600 -j 4 video_vp9 reader_mp4
    cargo +nightly fuzz run -O --debug-assertions reader_mp4 corpus/reader_mp4 seeds/reader_mp4

`run-all.sh` prints one line per target and exits non-zero when any failed; inputs that failed
are in `artifacts/<target>/`, logs in `logs/`. Reproduce and minimise one with

    cargo +nightly fuzz run -O --debug-assertions <target> artifacts/<target>/<file>
    cargo +nightly fuzz tmin -O --debug-assertions <target> artifacts/<target>/<file>

then add the minimised bytes as a regression test next to the fix in `dovo_core`.

## Seeds

- `seeds/` (committed): our own synthesized inputs (WAV/AIFF/AU/DSF/DFF/AMR/TTA/WavPack files and
  RealAudio/DTS-UHD/WMA Voice/Opus configurations), written by
  `cargo run --release --no-default-features --example make_seeds -- synth seeds`.
- `corpus/` (local, ignored): derived from third-party test media by `seed-corpus.sh`; never
  commit it.
- `regressions/`: minimised failing inputs in code another change owns, kept until that fix lands.
