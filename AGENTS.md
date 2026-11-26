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
