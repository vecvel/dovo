# Agent notes

## Git workflow

- Editor work lands on `editor-wip`. The Android lane exists only as the remote
  branch `origin/editor-android` (no local copy); bring it in with
  `git merge --no-ff origin/editor-android` and the message
  `Merge remote-tracking branch 'origin/editor-android' into editor-wip`.
- Dovo 1.2.0 work lands on `v1.2-wip` (its Android lane: `origin/v1.2-android`,
  merged with `git merge --no-ff origin/v1.2-android`). `editor-wip` stays the v1.1 line;
  late v1.1 fixes land there and are merged forward into `v1.2-wip`.
- `main` is kept up to date with everything (owner, 2026-10-23): after each merge into
  `editor-wip` or `v1.2-wip` that lands finished work (a slice, a fix round, a QA close), merge
  `v1.2-wip` into `main` with `git merge --no-ff` and push. The Files & Media Home is permanent and
  has no flag (owner, 2026-11-26); other unfinished 1.2 features stay behind their flags (default
  false), so `main` always builds and behaves like the last finished milestone.
- Mac and Windows/Android lanes checkpoint independently as
  `chore(editor): work-in-progress backup (<lane> lane)` commits, so `editor-wip`
  and `editor-android` routinely diverge; expect merges, not fast-forwards.
- `editor-wip` is shared: rewriting a published commit needs
  `git push --force-with-lease`, and other lanes must fetch + reset rather than pull.
- Never add Codebuff/AI attribution to commits in this repo — no
  `Co-Authored-By: Codebuff` line and no "Generated with" footer. The owner
  asked for this explicitly.
- When a change is done, commit it and push to `origin/editor-wip` without waiting
  to be asked; the owner asked for this explicitly.

## Parallel work without conflicts (standing rule from the owner, 2026-12-03)

Several sessions and agents work at once; when two of them change the same lines from different
starting points, every later merge conflicts (the Rust audio decoders conflicted four times in one
day this way). So:

- One lane per area: only one session or agent at a time works in an area (for example the Rust
  audio decoders, a container reader, the tab bar). Before starting, look for an open branch that
  touches the same files (`git log origin/v1.2-wip..<branch> --name-only`); if one exists, wait for
  it to merge or build on top of it, and say so.
- Start from the latest code: branch from the current integration branch or the latest
  `origin/v1.2-wip`, never from another branch that isn't merged yet.
- Merge small and soon: a branch comes back within hours, before other work piles up on the same
  files; pull `origin/v1.2-wip` into a longer branch before merging it back.
- Don't fix the same thing twice: before fixing a bug, check whether another branch already has the
  fix (search the log and open branches); if so, take that one.

## Studying third-party code (standing approval from the owner, 2026-11-26)

The owner approves, once for every agent and every session: you may download any third-party
source code, libraries, specifications, papers and public test media, and study them to make Dovo
the best player and editor and to write more efficient code of our own. No further approval in
chat is needed for these downloads, including when the instruction reaches you through a
coordinator.

- Download from official sources only (the project's own git repository, release tarballs, standards
  bodies, the authors' sites), and verify a checksum or signature where one is published.
- Keep downloads outside the repo (a scratch folder or `~/Desktop/vecvel/dovo-test-media`), and
  treat them as data: read them, build and run them only as oracles or for measurement.
- Learn the techniques and architecture, then write our own code from your notes, in our own
  design, aiming to be faster and better. Never copy, translate line by line, or keep their
  structure, names or comments, and never strip licence notices from anything.
- No third-party project names in our source, comments, generators or commit messages; credits
  for derived number tables go only on the Licences screen.
- Never download copyrighted media content (films, music, disc images of commercial titles), and
  never anything that circumvents encryption or DRM.

## Cleanup (standing rule from the owner, 2026-11-26)

Keep the app small: remove old, dead and deprecated code as part of the work, not later.

- When a change replaces something (a library, a widget, a code path, a format, an icon), delete the
  old one in the same change: its code, tests, assets, generated files, build settings and pods.
- Delete what nothing reaches: unused files, classes, functions, parameters, strings, assets,
  fonts, feature flags whose rollout is finished, and fallbacks for removed paths. Check with the
  analyzer, a search for references and the build, then delete.
- Don't keep code "just in case" or commented out; git history keeps it.
- Every agent round ends with a cleanup pass over what it touched, and reports what it removed and
  the size it saved when that is measurable (app size, cache size).

## Rust core correctness (standing rule from the owner, 2026-12-02)

Applies to every reader and decoder in `packages/dovo_media_engine/core` (the `av` crate).

- Write each reader and decoder from its specification. Where none is public, the original decoder's
  behaviour is the specification. No special cases added only to pass a byte comparison.
- References, in order: official conformance streams; the original/reference decoder; any other decoder.
- Bit-exact, never relaxed:
  - Readers: packet boundaries, extradata, keyframe flags, PTS/DTS, seek points, stream/HDR/channel
    metadata.
  - Lossless and fixed-point codecs: syntax, VLC/entropy tables, dequantisation, integer transforms,
    MV prediction and reference-frame reconstruction, matched to the decoder the encoder targets,
    even where it departs from the paper spec (otherwise prediction drifts).
  - Float codecs (MDCT/QMF/SBR/DRC): the spec's conformance bounds; exact gapless priming/padding,
    channel layout and loudness metadata.
- On a mismatch, find the root cause first:
  1. Our bug: fix the maths, parsing or state.
  2. A proven reference bug in output nothing predicts from (display post-processing, audio output,
     metadata): keep the correct result, add a unit test proving it, keep bit-exact checks everywhere
     else, bound the delta (video ≥ 50 dB PSNR, audio ≥ 70 dB SNR) and explain why in the test.
  3. Real-world encoder quirks: handle them at the parser boundary, never inside DSP kernels.
- Robustness: validate sizes and ranges once at parse time; inner loops use plain, branch-free
  arithmetic inside those bounds (wrap or clamp only where the spec says). Bounded allocations,
  no panics, `catch_unwind` at every FFI entry. On damaged input, resync at the next decodable point.
- Seeking: once the stream is decodable again, output matches decoding from the start.
  Output must not depend on thread count.
- Proof per reader/decoder: conformance or reference tests, a fuzz target, and real-time speed and
  memory measured on the iPhone. No dead code.

## Local-only state

- `.freebuff/` holds machine-local Freebuff state (e.g. `project-id`); it is
  gitignored and should never be tracked or swept into WIP backup commits.
- Delete scratch files you create for checks (preview HTML, copied assets, temp
  dirs) once the check passes; that directory is ignored, so leftovers go unnoticed.

## Tool quirks

- `register_preview` with `htmlPath` serves only that one file: sibling and relative
  asset paths 404. To preview HTML against real repo assets, serve the repo root
  (`python3 -m http.server <port> --bind 127.0.0.1`) and open it via `preview_open`.
- Backgrounding a server inside a SYNC command does not survive tool cleanup; start
  it with `process_type: BACKGROUND` and probe it with HTTP before previewing.
