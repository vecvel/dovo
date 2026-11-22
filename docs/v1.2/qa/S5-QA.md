# S5 · Rich subtitles (on-device): gate report

Slice S5 of 1.2.0 (BUILD_PLAN v1.2 §1A). The gate has three tickets: S5-W (wiring and legal,
§Wiring below), S5-Q (slice QA, the sections it adds below §Wiring) and S5-R (release candidate).
S5-W edits only §Wiring.

## Wiring

Ticket **S5-W**, Mac lane, on `v1.2-wip`, 2026-11-23. No feature work: the S5 surfaces (AIS-02…
AIS-07, AIS-12…AIS-26; AIS-27 is not scheduled, D-60 option a) were built by their own tickets
behind `DANAVIEW_AUTO_CAPTIONS` (§1A: v1.1's flag "extended" to the rich subtitles; default false,
never flipped in code). S5-W audits that wiring from the app root, wires the two app-level stores
that were left to AIS-37, gates the four S5 surfaces that ignored the flag, registers the licences
of the bundled Noto fonts, and adds the slice's privacy, terms and store-answer deltas.
`DANAVIEW_AI_STUDIO` stays off. Integration rights: the slice's share of AIS-37 (editor bootstrap)
and of INT-106 (privacy, terms, licences).

### Files

| File | Change |
|---|---|
| `lib/wiring/rich_subtitles_wiring.dart` (new, `OWNER: S5-W`) | `richSubtitlesWired`; `registerSubtitleFontLicenses()`: the OFL text of every bundled Noto family on the licences screen as "<family> (video editor script font)", in every build |
| `lib/router/app_router.dart` (`EXTENDED: S5-W`) | `registerAppLicenses()` also calls `registerSubtitleFontLicenses()` |
| `packages/danaview_editor/lib/src/app/editor_bootstrap.dart` (`EXTENDED: S5-W`) | `EditorBootstrap.richSubtitleOverrides(runtime)`, included in `overridesFor`: with the flag on, `fontLibraryProvider` = `FileFontLibraryStore` and `subtitlePresetStoreProvider` = `FilePresetStore` over the runtime's roots; empty with the flag off. `lib/main.dart` needs nothing new (`editorAppOverrides` → `overridesFor`) |
| `packages/danaview_editor/lib/src/editor/panels/subtitle_io.dart` (`EXTENDED: S5-W`) | **Fix (D-S5W-1):** with the flag off the import reads the v1 cues (`draftsOf`, `draftSpeakersOf`), the result sheet lists no mapping, the caption file export sheet shows no option rows and `fileBytesOf` writes `SubtitleFileOptions.v1` (the 1.1 bytes) |
| `packages/danaview_editor/lib/src/editor/flows/export/export_sheet.dart` (`EXTENDED: S5-W`) | **Fix (D-S5W-1):** the video export's side-file option rows only with the flag (the side files themselves go through `fileBytesOf`, so they are v1 with it off) |
| `packages/danaview_editor/lib/src/editor/panels/font_picker.dart` (`EXTENDED: S5-W`) | **Fix (D-S5W-2):** the v1 picker lists the 13 Noto families only with the flag; off, it is 1.1's ten curated families |
| `packages/danaview_features/lib/src/flags.dart` (`EXTENDED: S5-W`) | `FeatureFlags.richSubtitles` (`DANAVIEW_AUTO_CAPTIONS`) with its test override, read only by the legal text |
| `packages/danaview_features/lib/src/more/legal_texts.dart` (`EXTENDED: S5-W`) | S5 privacy and terms blocks, only in builds with the flag (below) |
| `packages/danaview_editor/test/panels/subtitle_io_v2/{subtitle_file_options,subtitle_file_sheets,export_side_files_v2}_test.dart`, `test/text/font_catalog_v2/font_picker_noto_test.dart` (`EXTENDED: S5-W`) | The AIS-21 / AIS-22 tests turn the flag on in `setUp` (they test the flag-on surfaces); the Noto picker test gains the flag-off case |
| `test/v12/wiring/s5_wiring_test.dart`, `test/v12/legal/s5_rich_subtitles_text_test.dart` (new) | Gate tests |

### What is wired (flag on)

The editor exists on iOS and Android only (v1.1 D-17); on macOS, Windows and Linux
`EditorBootstrap.unavailable()` wires nothing, whatever the flag. Every row below is hidden with
the flag off (the editor is exactly 1.1's) and needs no network.

| S5 surface | Ticket | Where it is reached | Gate | Status |
|---|---|---|---|---|
| Transcript view | AIS-17 | captions panel header "Transcript", `transcriptView` (T) | binding `_visible`, the panel's section fallback | done |
| Rich text styles (B / I / U / clear), cue placement, speakers | AIS-18 | transcript and cue section, `cueStyle*`, `cuePlacement`, `speakers`; on-preview cue drag for a cue with its own placement | bindings; cue section only with the flag; drag only for a placed cue | done |
| Timing tools (split / merge at cursor, snap to speech, estimate word timings) | AIS-19 | transcript and cue section, ⌘/Ctrl+Enter | bindings; word-boundary snapping only where words exist | done |
| Karaoke settings, remove / review emojis | AIS-20 | track menu rows "Karaoke…", "Remove all emojis…", "Review emojis…" | bindings (rows shown only while bound and enabled) | done |
| SRT/VTT v2: import mapping, file options, side-file options | AIS-21 | captions panel Import / Export; video export's side files | **flag added in S5-W** (D-S5W-1) | fixed |
| Word timings on generated cues | AIS-15 | Auto captions (v1.1 flow) | Auto captions themselves need the flag | done |
| Bundled Noto fonts: fallback chain | AIS-22 | every caption and title layout (preview and export) | unflagged by design (D-S5W-6) | by design |
| Bundled Noto fonts in the picker | AIS-22 | font picker (v1 and v2) | **flag added to v1 in S5-W** (D-S5W-2); v2 is flagged | fixed |
| Font picker v2, Import font…, missing-font banner, font loader | AIS-25 (AIS-23, AIS-24) | Style section / text panel font picker; editor open | `fontsV2Enabled` + the library (`fontLibraryStoreOrNullProvider`) | done; library **wired in S5-W** |
| Settings › Video editor › Fonts | AIS-25 | `/settings/editor` (Settings › Video editor) | shown only while the library is available | done |
| Caption presets sheet, Style section preset row | AIS-26 (AIS-23) | `subtitlePresets`; Style section | binding; `presetStoreOrNullProvider` | done; store **wired in S5-W** |
| Auto captions section | UX-38 | `/settings/editor` | `EditorFlags.autoCaptionsEnabled` | done (v1.1) |
| Engine font pick kind | AIS-24 | Import font… (Files only) | used only by the import flow | done |
| On-demand CJK packs | AIS-27 | — | not scheduled (D-60 option a: system CJK) | n/a |

Stores (both app-level, shared by every project; nothing written until the user imports a font or
saves a preset): `FileFontLibraryStore` in `<support>/danaview/editor/fonts/` (`<sha256>.ttf|otf` +
`index.json`, no paths stored) and `FilePresetStore` in
`<support>/danaview/editor/presets/subtitle_presets.json`. Both sit in the editor's support tree,
so they follow the editor projects: in device backups on iPhone and iPad, out of Android's Auto
Backup, cloud backup and device transfer (`danaview/editor` exclusions, v1.1 D-43 f). Before S5-W
the controllers reached equivalent stores through a fallback over `editorRuntimeProvider`; the
explicit wiring makes the AIS-01 root providers real (AIS-37 inherits it).

**Unbound action id (D-S5W-7):** `EditorActionId.importFont` has metadata but no binding; "Import
font…" is reached from the picker and Settings › Video editor › Fonts, which is all U16 asks for.

### Flag set of the S5 build

- S5-R passes `--dart-define=DANAVIEW_EDITOR=true --dart-define=DANAVIEW_AUTO_CAPTIONS=true
  --dart-define=DANAVIEW_FILES_HOME=true` and `DANAVIEW_PHOTO_EDITOR=false`, `DANAVIEW_BEAUTY=false`,
  `DANAVIEW_AI_STUDIO=false`: the S4 set (S5 adds no define; it extends `DANAVIEW_AUTO_CAPTIONS`).
  Version stays **`1.0.0+1`**; FIX-S1R-1 (no dart-defines in the fastlane lanes) still applies.
- With `DANAVIEW_AUTO_CAPTIONS` off the S5 Dart side is absent (`s5_wiring_test` "rich subtitles
  off"): no store override, no font library or presets, every S5 action hidden with no shortcut,
  1.1's SRT/VTT import and bytes, no Fonts or Auto captions section, the picker's curated ten. The
  Noto files and the fallback chain are in every build (D-S5W-6).
- `DANAVIEW_AI_STUDIO` off: with the S5 set every AI action is hidden and unrunnable (tested).

### Privacy policy, terms and licences

`legal_texts.dart` gets four constant blocks that join the documents through
`if (FeatureFlags.richSubtitles)` (`DANAVIEW_AUTO_CAPTIONS`), each bullet qualified "On iPhone, iPad
and Android" (the editor is hidden on desktop):

- **What Danaview stores on your device** (`richSubtitlesStoredBullets`): *Imported fonts* — copies
  in Danaview's storage on this device, usable by every project, the picked file never changed, kept
  with the editor projects so not in Android device backups; *Caption presets* — one file on this
  device shared by all projects.
- **Files and permissions** (`richSubtitlesPermissionBullets`): *Fonts* — a font import receives only
  the file picked in the system file picker; *Captions* — styling, word timings and karaoke, timing
  and emoji tools, fonts, presets and caption file import / export all work on the device, nothing
  is uploaded.
- **Your choices** (`richSubtitlesChoiceBullets`): delete imported fonts in Settings › Video editor ›
  Fonts (captions using one show in Figtree), and presets in the Caption presets sheet.
- **Terms of Use:** new section "Fonts and caption styles" right after "Editing and exports": import
  only fonts you may use in videos you make and share; Danaview flags a font whose licence restricts
  embedding but doesn't check your licence; the bundled Noto fonts are listed with their licences.
- No host is named or added (S5 is on-device only; ARCH v1.2 §9.1 unchanged; the CJK pack host N-5
  is not used). `legalEffectiveDate` stays with the owner at S5-R.
- **Licences:** the 13 Noto families (OFL-1.1, Noto Project Authors; `danaview_editor_fonts/noto/*/OFL.txt`,
  provenance and SHA-256 in `FONTS.md`) were bundled by AIS-22 but their entries were left to AIS-37,
  so the licences screen did not list them (D-S5W-3). S5-W registers them in every build (the files
  ship in every build) as "<family> (video editor script font)"; the curated content fonts stay
  "(video editor content font)". Nothing is downloaded.

### Store-answer deltas (for S5-R and AIS-41)

| Store item | S5 delta |
|---|---|
| App Store App Privacy | Unchanged: "Data Not Collected". Imported fonts and presets stay on the device, never sent |
| Privacy manifests | Unchanged. The font pick (AIS-24) copies through the existing `MediaPicker` (`attributesOfItem` for the size); `danaview_editor_engine`'s manifest already declares FileTimestamp, DiskSpace and SystemBootTime |
| App Store review note | None needed (no new permission, account or network use). Optional line: "Users can import their own .ttf/.otf fonts for captions; they are stored on the device only." |
| Export compliance | Unchanged |
| Google Play Data safety | Unchanged: no data collected or shared |
| Google Play permissions | None added (fonts come through the Storage Access Framework picker) |
| Android backup | Unchanged rules: fonts and presets are under `files/danaview/editor`, already excluded |
| Install size | The Noto set adds about 2.7 MB to the iOS app (measured in S4-R2), inside the 8 MB budget of V2-216 |

### Tests (S5-W)

`test/v12/wiring/s5_wiring_test.dart` (14 tests, green plain and with
`--dart-define=DANAVIEW_EDITOR=true --dart-define=DANAVIEW_AUTO_CAPTIONS=true --dart-define=DANAVIEW_FILES_HOME=true`):
the app root's own composition (`editorAppOverrides` of `lib/main.dart` over a real
`EditorBootstrap.createRuntime` in a temp folder; only the editor engine and the speech service
faked):

- flag off: no S5 override, both root providers unconfigured, no library or presets, every S5
  action hidden, unrunnable and without a shortcut, nothing created under the support root; SRT/VTT
  import of the v2 fixtures yields v1 drafts (no spans, words or speakers) and every export, even
  with `SubtitleFileOptions.all`, equals `SubtitleCodec.serialize`; booted `DanaviewApp` →
  `/settings/editor` has no Fonts or Auto captions section; the v1 picker lists the ten curated
  families and no Noto;
- flag on, iOS and Android: both stores over the runtime's roots and the same instances behind
  `fontLibraryStoreOrNullProvider` / `presetStoreOrNullProvider`, controllers available, a real
  font import (`BebasNeue-Regular.ttf` fixture) lands as `<sha256>.ttf` in
  `<support>/danaview/editor/fonts/` with the picked file kept, a preset saved to
  `subtitle_presets.json`; every S5 action visible, T and ⌘/Ctrl+Enter bound, every AI action hidden;
  SRT/VTT import maps styles, words and speakers and the export applies the D-54 defaults; booted
  `DanaviewApp` → `/settings/editor` shows Auto captions and Fonts (Import font…, empty state);
- macOS, Windows, Linux: no runtime, no store, no library, no presets, with the flag on;
- licences: `registerAppLicenses()` (twice) lists each of the 13 Noto families once with its OFL
  text, and the ten curated content fonts as before.

`test/v12/legal/s5_rich_subtitles_text_test.dart` (9 tests, green plain and with the flag): content
of every block, the platform qualifier on every bullet, the places the choices name exist (Fonts
section, Figtree fallback, "Caption presets"), no host, the blocks are in the policy and the terms
exactly when the build has the flag (terms section right after "Editing and exports"), Android
excludes `danaview/editor` in all three places, every Noto family is bundled with its OFL text and a
FONTS.md provenance row.

Also run green: `test/v12/wiring/` (S1–S5), `test/v12/legal/`, `test/editor_wiring_test.dart`,
`test/editor_entry/legal_texts_test.dart`, `test/editor_entry/licenses_screen_test.dart`,
`test/privacy_policy_host_test.dart`, `test/architecture/dependency_rules_test.dart`; in
`danaview_editor`: `test/app`, `test/settings`, `test/flows/export`, `test/panels/subtitle_io`,
`test/panels/subtitle_io_v2`, `test/text/font_catalog_v2`, `test/text/fonts_v2`,
`test/panels/presets`, `test/panels/text/font_wiring_test.dart` (plain; the S5 ones also with the
flag); `flutter analyze --fatal-infos` clean on every touched file.

### Defects and open items

| # | Item | Owner | Status |
|---|---|---|---|
| D-S5W-1 | AIS-21's additions ignored the flag: with `DANAVIEW_AUTO_CAPTIONS` off the import mapped spans, words and speakers, the result sheet listed the mapping, both export sheets showed the D-54 option rows and the files were written with the D-54 defaults (e.g. RTL marks on an auto-RTL track) instead of 1.1's bytes | S5-W | fixed in S5-W |
| D-S5W-2 | The v1 font picker listed the 13 Noto families with the flag off | S5-W | fixed in S5-W |
| D-S5W-3 | The Noto families' OFL texts were not on the licences screen (AIS-22 left them to AIS-37), although the fonts ship in every build | S5-W | fixed in S5-W |
| D-S5W-4 | `fontLibraryProvider` and `subtitlePresetStoreProvider` were never overridden (the controllers used a fallback over the runtime's roots) | S5-W | wired in S5-W |
| D-S5W-5 | ARCH v1.2 V2-04 / V2-221 say rich subtitles, fonts and presets ship unflagged under `DANAVIEW_EDITOR`; BUILD_PLAN §1A (later, owner 2026-10-22) puts them behind `DANAVIEW_AUTO_CAPTIONS`, and the code follows §1A. Every candidate since S1 passes both defines, so the S4 candidate already carried the S5 code (N-S4R-1); the two readings differ only in a build with the editor and without Auto captions | lead (ARCH owner) | open: reconcile V2-04's text with §1A |
| D-S5W-6 | With the flag off the bundled Noto fallback chain (AIS-22) still draws Arabic, Hebrew, Indic and Thai glyphs in captions and titles with Noto instead of the system fonts (same in preview and export, V2-212). Not gated: it would change `fontsVersion` and every sprite key | AIS-22 / lead | open, low (by design) |
| D-S5W-7 | `EditorActionId.importFont` has metadata but no binding (no tool or shortcut reaches it; the picker and Settings do) | AIS-25 | open, low |
| D-S5W-8 | `test/app/availability/editor_availability_test.dart` ("defaults to false") and `test/app/ai_studio_flag_test.dart` ("no shortcut yet") fail when the package's tests are run with `DANAVIEW_EDITOR` / `DANAVIEW_AUTO_CAPTIONS` defines; they are plain-run tests (not changed by S5-W) | UX-01 / AIS-01 | open, low (run them plain) |
| — | `legalEffectiveDate`, the owner's review of the S5 wording, regenerating the hosted privacy page from a build with the flag | S5-R with the owner | open |
| — | For S5-Q: drive every surface of the table above on the iOS Simulator (iPhone 17 Pro) with the flag on and off: transcript, styles, placement drag, speakers, timing tools, karaoke, emoji tools, presets (save in one project, apply in another), Import font… through Files (AIS-24's manual pick), the missing-font banner after deleting a used font, Settings › Video editor › Fonts, SRT/VTT import and export with options; the network guard (no socket in any S5 flow); persistence of the font index and presets across a relaunch; the overflow / accessibility matrix of the new sheets | S5-Q | open |

## Slice QA

Ticket **S5-Q**, Mac half, on `v1.2-wip`, 2026-11-23, 00:05–00:45. Tree: `6f1a59ba` (the S5 feature
tickets and S5-W) plus S5-Q's files below. Owner's lean-QA rule (2026-11-22): **one** focused iOS pass
of the S5 features (the S5 E2E with the S5 flag set, the S5 packages' tests, `home_preservation.sh`,
the overflow / accessibility matrix of the new surfaces); no v1.1 full-suite batches. Every simulator
step ran on the owner's booted **iPhone 17 Pro** (iOS 26.5, `03808BF6`); no other simulator was
booted, the iPad Pro 13 was not touched, and the installed app, its data, its App Group container and
its preferences were put back after every run (binary and data checked equal to the copies). QA
changed no product code except one dartdoc line (FIX-S5Q-1). The Android Emulator half runs on the
Windows laptop (**pending: Windows**, does not block the iOS gate).

**Gate verdict (Mac half): green.** Everything S5 does works on the simulator with the real engine,
the real Whisper pipeline and the real stores, reads back correctly and survives closing and reopening
the project; the karaoke highlight is burned into the export and grows word by word; no S5 flow
creates an `HttpClient`. One test-contract failure in an S5 file was fixed (FIX-S5Q-1); the other
findings are low (FIX-S5Q-2 test infrastructure, O-S5Q-1 / O-S5Q-2 product questions).

### 1. S5 packages and suites

| Package / suite | Command | Analyze | Tests |
|---|---|---|---|
| `danaview_editor`: transcript, rich text, presets, timing, subtitle IO v1 + v2, karaoke, emoji, fonts v2, font catalog v2, rich overlay, settings, font wiring | `flutter analyze --fatal-infos`; `flutter test -j 2 --dart-define=DANAVIEW_EDITOR=true --dart-define=DANAVIEW_AUTO_CAPTIONS=true test/panels/{transcript,rich_text,presets,timing,subtitle_io,subtitle_io_v2,karaoke} test/flows/emoji test/text/{fonts_v2,font_catalog_v2} test/preview/rich_overlay test/settings test/panels/text/font_wiring_test.dart` | clean | **630 pass** |
| `danaview_editor_core`: cue text ops, layout v2, rich cue validation, rich compile, rich codec, preset and font stores, rich commands, sfnt, emoji, s1→s2 migration, speech snap, AI cue commands, rich model | `flutter analyze --fatal-infos`; `flutter test -j 2` on those 14 directories | clean | **682 pass** |
| `danaview_transcription`: word timings (AIS-15) | `flutter test -j 2 test/segmentation/words test/pipeline/words` | clean | **57 pass** |
| `danaview_editor_engine_api`: rich render prep, API contract | `flutter test -j 2 test/render_prep/rich test/contract` | clean | **152 pass, 1 fail → FIX-S5Q-1 → 153 pass** |
| `danaview_editor_engine`: services (AIS-24's font pick kind) | `flutter test -j 1 test/services` | — | **85 pass** |
| Root S5 wiring and legal: `test/v12/wiring/s5_wiring_test.dart`, `test/v12/legal/s5_rich_subtitles_text_test.dart` | `flutter test -j 1`, plain and with `DANAVIEW_EDITOR`, `DANAVIEW_AUTO_CAPTIONS`, `DANAVIEW_FILES_HOME` | — | **23 pass; 23 pass** |
| HOM-15 preservation suite | `scripts/ci/v12/home_preservation.sh -j 1` (flag off and on inside) | — | **403 pass** |
| S5-Q matrix `packages/danaview_editor/test/s5_qa/s5_a11y_matrix_test.dart` (§5) | `flutter test -j 1 test/s5_qa` | clean | **45 pass** |
| Ticket matrices on the **full** ARCH §17.9 matrix (14 sizes × 0.85 / 1.0 / 1.35 × keyboard) | `flutter test -j 2 --dart-define=DANAVIEW_SURFACE_MATRIX=full` transcript, rich text, presets, timing, emoji/karaoke matrices | — | **1 597 pass** |
| Analyze of S5-Q's files | `flutter analyze --fatal-infos integration_test/v12/s5`; `packages/danaview_editor`: `test/s5_qa` | clean | — |

Not re-run (lean QA): the v1.1 suites, the other `test/v12` directories, the goldens of the S5 tickets
outside the directories above, the native XCTests (S5 adds no native code beyond AIS-24's pick kind,
covered by `danaview_editor_engine/test/services`).

### 2. S5 E2E on the iOS Simulator (iPhone 17 Pro, iOS 26.5)

`integration_test/v12/s5/s5_rich_subtitles_test.dart` (`// OWNER: S5-Q`) boots the app as
`lib/main.dart` does through the QA-00 suite's support (`integration_test/editor/support`: real
router, `editorAppOverrides` → `EditorBootstrap.richSubtitleOverrides` with the real
`FileFontLibraryStore` and `FilePresetStore` over the app's own roots, the production
`MobileEditorEngine`, the real Whisper pipeline). Only the system pickers and the export handoff go
through the suite's seams. Inputs are local: the ENG-05 media (`frame_counter_1080p30.mp4`,
`speech_10s.m4a`), the tiny model and the VAD staged from `~/danaview-models` through
`ModelStore.installFromFile` (no download), the SRT/VTT v2 fixtures and the OFL `BebasNeue-Regular.ttf`
fixture of `danaview_editor_core`. Run by `integration_test/v12/s5/tool/run_s5_e2e_ios.sh` (new; the
S4-Q procedure: copies the installed app, data, App Group container and preferences aside, runs
`flutter test --no-uninstall` with `DANAVIEW_EDITOR`, `DANAVIEW_AUTO_CAPTIONS`, `DANAVIEW_FILES_HOME`
on and `DANAVIEW_AI_STUDIO` off, restores and verifies). The owner's `flutter run` session lost its
connection (accepted).

**Result: 1 test, passed** (00:29–00:30; Xcode build 16.7 s, scenario 51.2 s). Earlier runs of the
same session were iterations on the test itself (the Edit hub, FIX-S5Q-2; a lazy transcript list;
list equality inside records; the preset's speaker display, O-S5Q-1); none found a product defect.

| Step | Result |
|---|---|
| Settings › Video editor › Fonts › Import font… (Files pick of kind `font`, the rights reminder, the library) | pass: `usr_08e4623805102d81` in the library and its row in Settings |
| Auto captions on the speech clip ("This clip", tiny model) | pass: 3 cues, **34 words, every cue with word timings** (AIS-15), every word inside its cue; 1 415 ms |
| Transcript view (T action) | pass: Transcript section of the caption lane, 3 rows (lazy list scrolled), a row's time button seeks the playhead to the cue (6 233 334 µs) |
| Rich styles | pass: italic span over the first word (the toolbar's `ApplyCueStyle` with a grapheme range); Bold and Underline from the registry on another cue, Clear removes them and leaves the other cue's span; Placement opens the cue section |
| Speakers | pass: speaker editor → Add → "Anna" → Save writes the speaker table; assigned to the first cue, shown as prefix (burned in as "ANNA:") |
| Timing tools | pass: split at the playhead (1 000 000 µs) → 4 cues, merge with previous → 3 cues with the original range and words; snap to speech moved a cue end −200 000 µs; estimate after clearing a cue's words → 6 estimated words |
| Presets | pass: built-in "YouTube classic" applied from the presets sheet (`presetRef`); the imported font and karaoke **Fill** (Karaoke sheet) set on the track; "Save current style as preset" through the sheet's prompt → user preset `up_…` holding the font and Fill |
| SRT/VTT v2 import | pass: `styles.vtt` → the summary lists the mapped styles, 3 cues with 5 spans on a new lane |
| SRT/VTT v2 export | pass: VTT with speaker names and karaoke timings → parses back to 3 cues with 34 word timings, `<v Anna>`, the italic span; SRT → 3 cues, no issues |
| Video export (720p H.264, karaoke lane burned in, the VTT lane not) | pass: conformant MP4 (1280×720, 10.2 s, H.264 + AAC; ffprobe agrees), 1 767 964 B in 4.2 s; **karaoke probe** (a 13-word cue, freeze frames of the export): highlight samples **0 → 968** from the first word's start to the last word's end. The frames show Bebas Neue, the italic first word and the speaker prefix |
| Close and reopen project A | pass: every cue's range, text, spans, words, speaker and override equal; karaoke Fill, the imported font and the speaker table kept (schema 2) |
| Project B | pass: a new caption + the user preset → the imported font and karaoke Fill come with it; Review emojis: Keep 🎉, Remove 👍; Remove emojis clears the rest |
| Missing font | pass: the font deleted from the library (as Settings › Fonts › Delete does) → reopening B shows the missing-font banner → Import font… re-links the same id → banner gone |
| On disk | pass: `<support>/danaview/editor/fonts/<sha256>.ttf` + `index.json` and `presets/subtitle_presets.json` in the editor support tree; the picked font file unchanged |
| Network | pass: **0** `HttpClient` created at boot and during every S5 flow (HttpOverrides spy) |

Evidence (not committed): `build/e2e/s5_out/03808BF6-…/` (`s5_export.mp4`, `s5_track.vtt`,
`s5_track.srt`, `manifest.json`, the run log).

Not done in this lean pass: the flag-off run on the simulator (S5-W's flag-off tests run plain, §1);
the iPad (left alone); real finger checks on the simulator (the rich editor's text selection, the
on-preview cue drag: the ticket tests drive them); the AIS-24 document picker UI itself (seam);
VoiceOver on a device and the AIS-39 device budgets (deferred: no device available); a kill-and-relaunch
of the app process (the stores were read back from disk and the project reopened from its store in
the same process; §4).

### 3. v1.1 suite

Not re-run (owner, lean QA 2026-11-22). With `DANAVIEW_AUTO_CAPTIONS` off the S5 Dart side is absent
(S5-W's flag-off tests, §1) and the HOM-15 preservation suite is green (§1).

### 4. Persistence (QA-106 scope for S5)

S5 stores imported fonts (`<support>/danaview/editor/fonts/<sha256>.ttf|otf` + `index.json`), user
caption presets (`<support>/danaview/editor/presets/subtitle_presets.json`) and schema 2 project data
(spans, words, speakers, karaoke, presets refs, fonts by id). Shown in §2: the project reopens with
every rich field equal; the font index and the preset file are on disk in the editor support tree and
were read back from disk; deleting a font leaves the project's id in place and the banner re-links the
same file to the same id. Backup classes: the editor support tree is in iPhone and iPad device backups
and out of Android's backups (S5-W). Device backup / restore: deferred: no device available.

### 5. Overflow and accessibility (QA-105 scope for S5)

The S5 tickets' own matrices (transcript, rich text with the speaker and emotion editors, timing,
presets, karaoke and emoji, subtitle file sheets, fonts) check overflow, the owner UI rules, neutral
borders and 44 px heights on the ARCH §17.9 surfaces; none of them ran Flutter's accessibility
guidelines. S5-Q adds `packages/danaview_editor/test/s5_qa/s5_a11y_matrix_test.dart`
(`// OWNER: S5-Q`): every new surface opened through its real entry (registry action, panel route,
sheet button) in the tickets' rigs.

| Check | Surfaces | Sizes | Result |
|---|---|---|---|
| No exception (overflow) | transcript view, rich cue editor + style toolbar, cue section (placement, speaker, word timings), speaker editor, Style section preset row, presets sheet, Karaoke sheet, Remove emojis, emoji review, Settings › Fonts with an imported font | 402×874 @1.0 and @1.35 (the owner's phone), 280×500 @0.85 and @1.35, 1280×800 @1.35 | **pass (45)** |
| Every tappable node labelled (`labeledTapTargetGuideline`) | same | same | pass |
| Every tappable node ≥ 44×44 (`iOSTapTargetGuideline`) | same | same | pass |
| Text contrast (`textContrastGuideline`, WCAG AA) | same | 402×874 @1.0 | pass |
| Ticket matrices on the full ARCH §17.9 matrix (84 surfaces) | transcript, rich text, presets, timing, karaoke / emoji | 280–1280, 0.85 / 1.0 / 1.35, keyboard 0 / 40 % | **pass (1 597)** |

VoiceOver on the S5 screens: deferred: no device available.

### 6. Network guard (QA-103 scope for S5)

- S5 adds **no host** (on-device only; ARCH v1.2 §9.1 unchanged; the CJK pack host N-5 unused).
  Static scan of the 103 files owned or extended by AIS-02…AIS-27 (`danaview_editor_core`,
  `danaview_editor`, `danaview_transcription`, `danaview_editor_engine(_api)`, `danaview_editor_fonts`,
  `lib/`) for `HttpClient`, `package:http`, sockets, `URLSession`, `NSURLConnection`, `Uri.http(s)` and
  URLs outside comments: **none**. (`danaview_editor_fonts/tool/fetch_fonts.dart` is AIS-22's
  build-time fetch of the Noto files from the official upstream, not shipped.)
- Rule 30 scan of the same files for `print`, `debugPrint`, `NSLog`, `os_log`: every line logs a
  type, a code or a count; no file name, path, font name or cue text. The E2E's device log holds no cue
  text, font or file name from the app.
- HttpOverrides spy: no `HttpClient` in the E2E (§2).

### 7. Android Emulator half

Pending: Windows lane (the S5 E2E with the same defines on API 35; SAF font pick, AIS-24's Android
section; `bmgr` check that `files/danaview/editor/{fonts,presets}` stay out of Auto Backup). Does not
block the iOS gate.

### 8. Defects and observations (FIX tickets; block the gate unless marked low)

| # | Item | Evidence | Owner | Status |
|---|---|---|---|---|
| FIX-S5Q-1 | `danaview_editor_engine_api` API contract test failed: `GlyphHighlight` (added by AIS-13 to `render_prep/text_layout_engine.dart`) had no dartdoc link to an ARCH section or decision | `test/contract/api_surface_test.dart` "every public top-level type has dartdoc that links an ARCH section or decision" | AIS-13 | **fixed in S5-Q** (the dartdoc names D-52 and D-68; 153 pass) |
| FIX-S5Q-2 | The QA-00 E2E driver's `E2eApp.openProjectsFromHome` waits for the Projects screen after the Home's Editor button, but with `DANAVIEW_FILES_HOME` on that button opens the Edit hub (owner 2026-11-22): every QA-00 scenario that creates a project times out with the S2+ flag set. S5-Q's test goes through the hub's "See all" itself | first S5 run: "Timed out after 30 s waiting for Projects screen" with the hub on screen | QA-00 support (`integration_test/editor/support/e2e_app.dart`) with the Edit hub ticket | open, low (test infrastructure) |
| O-S5Q-1 | Applying a preset resets the track's speaker display (D-62: a preset holds style, karaoke, position, **speaker display** and emotion styles), so after "YouTube classic" a track that showed "Anna:" shows no names and its VTT export drops `<v Anna>` until the display is set again | §2: "display after the presets none" | AIS-26 / lead (D-62) | open, low (by design; consider keeping a track's speaker display when the preset's is the default) |
| O-S5Q-2 | "Save current style as preset" saves the values but leaves the track linked to the preset it came from (shown as "Modified"); the new preset is applied only when picked | §2: reopened track's `presetRef` is `builtin.youtubeClassic` | AIS-26 | open, low (product question) |
| D-S5W-5…8 | As §Wiring | — | as §Wiring | unchanged |
| — | §Wiring's open item "For S5-Q" | answered by §2 (every surface driven with the flag on, presets across two projects, Import font… and the re-link, SRT/VTT with options), §4, §5, §6; the flag-off simulator run and a process kill-and-relaunch were left out by the lean-QA rule (flag off is covered by S5-W's tests) | S5-Q | closed for the Mac half |

### Files added or changed by S5-Q

| File | Change |
|---|---|
| `integration_test/v12/s5/s5_rich_subtitles_test.dart` (new) | The S5 E2E (§2) |
| `integration_test/v12/s5/tool/run_s5_e2e_ios.sh` (new) | Runs it on the booted device with `--no-uninstall` and puts the installed app, its data, its App Group container and its preferences back afterwards; never boots, shuts down or erases a simulator |
| `packages/danaview_editor/test/s5_qa/s5_a11y_matrix_test.dart` (new) | The S5 accessibility matrix (§5) |
| `packages/danaview_editor_engine_api/lib/src/render_prep/text_layout_engine.dart` | FIX-S5Q-1: one dartdoc line (AIS-13's `GlyphHighlight`) |

## Release candidate

Ticket **S5-R** (Mac half), on `v1.2-wip`, 2026-11-23, 00:33–00:50. **Gate check:** S5-Q (§Slice QA) is
green on the Mac half (its open findings are low), so the candidate was built. Nothing was signed,
uploaded or changed in the signing settings; no flag was flipped in code; the version files were not
touched (`pubspec.yaml` `1.0.0+1`, `app_info.dart` `1.0.0`); nothing was downloaded. This section is the
only file S5-R changed.

**Tree.** `6f1a59ba` (the S5 feature tickets, S5-W and S5-Q's product fix) with S5-Q's uncommitted report
and E2E edits; the backup job committed those two files as `9aff2461` while the archive built, so the
library code of the candidate is exactly `9aff2461`. Unlike the S4 candidate (N-S4R-1) no builder had
uncommitted product code in the checkout. Since the S4 candidate (`abe9760c`) no native iOS file changed
(`ios/`, `packages/*/ios`): 131 files, all Dart, tests and docs. After the builds (00:50) another
builder started a copy-only change in the same checkout (`fonts_strings.dart`, `presets_strings.dart`,
`legal_texts.dart`: the "show in Figtree" wording of the font-deletion lines, with their tests); it is
**not** in this candidate. If it lands before signing, the signed build is that commit plus this
command (copy only; the checks above don't depend on it, but the owner's legal review should read the
landed wording).

### iOS release build

```text
LANG=en_US.UTF-8 flutter build ipa --release --no-codesign --build-name=1.0.0 --build-number=1 \
  --dart-define=DANAVIEW_EDITOR=true --dart-define=DANAVIEW_AUTO_CAPTIONS=true \
  --dart-define=DANAVIEW_FILES_HOME=true --dart-define=DANAVIEW_PHOTO_EDITOR=false \
  --dart-define=DANAVIEW_BEAUTY=false --dart-define=DANAVIEW_AI_STUDIO=false
```

The S5 flag set of §Wiring "Flag set of the S5 build" (the S4 set: S5 adds no define, it extends
`DANAVIEW_AUTO_CAPTIONS`); `DANAVIEW_AI_STUDIO` (S6), `DANAVIEW_PHOTO_EDITOR` (S8) and `DANAVIEW_BEAUTY`
(S9) off. `WhisperCore.xcframework --status` still says **stale** (N-S4R-2: the stamp records Xcode
26.6, the machine has 27.2; same sources); used as is, nothing rebuilt or downloaded.

| Check | Result |
|---|---|
| Build | **pass**, Xcode archive 110.8 s (2 min 1 s in all): `build/ios/archive/Runner.xcarchive` (257.5 MB with dSYMs; S4 257.1 MB). `--no-codesign` skips the IPA export. Flutter's only warning: the default launch image (owner asset, as S1–S4) |
| Info.plist (archived `Runner.app`) | `1.0.0` / `1`, `MinimumOSVersion 15.0`, `com.vecvel.danaview`; `NSPhotoLibraryUsageDescription`, `NSPhotoLibraryAddUsageDescription` the S2 texts; `LSSupportsOpeningDocumentsInPlace true`, `UIFileSharingEnabled true`. S5 adds no key (no permission: fonts come through the document picker) |
| Document types | all five as S3/S4: Video Media **Owner**; Image, PDF Document, Office Document, Text Document **Alternate** |
| Share Extension | `PlugIns/DanaviewShare.appex` (172 KB): `com.vecvel.danaview.share`, `1.0.0` / `1`, min 15.0, `com.apple.share-services` |
| Privacy manifests | unchanged from S4: app and appex (FileTimestamp `C617.1`, DiskSpace `E174.1`, no tracking), `danaview_pdf_privacy` (FileTimestamp `C617.1`, DiskSpace `E174.1`), `danaview_editor_engine` (FileTimestamp, DiskSpace, SystemBootTime: covers AIS-24's font pick, §Wiring "Store-answer deltas"), `danaview_library_native`, `danaview_whisper`, Flutter, file_selector, shared_preferences, wakelock_plus, package_info_plus; 11 manifests, no collected data |
| `check_ios_min_os.sh --min 15.0` on the archived `Runner.app` | **OK**: 30 binaries (S4 30), 1608 strongly bound symbols probed (S4 1608), weak allowlist BackgroundTasks; the weak-linked list as S4 (incl. Flutter 3.50's `_Translation_SwiftUI`) |
| `nm -um` `NEWLAPACK` on `Runner`, `Frameworks/*` and the appex | none |
| Bundled Noto set (AIS-22) | in `App.framework/flutter_assets/packages/danaview_editor_fonts/noto/`: 13 families, 26 `.ttf` (2 630 256 B) + 13 `OFL.txt`, 2 687 118 B in all, byte-identical to the S4 candidate's |
| App Group entitlement | not in the unsigned bundle (`--no-codesign`); sources unchanged since S3 (`group.com.vecvel.danaview` in both targets). Confirm on the owner's signed archive (checklist item 6) |

**Size** (unsigned, archive's `Runner.app`, same method as S2–S4):

| Measure | S4 candidate | S5 candidate | Delta |
|---|---|---|---|
| `Runner.app` on disk | 71.4 MB (73 156 KB) | **71.7 MB (73 416 KB)** | +260 KB (+0.36 %) |
| `Payload/Runner.app` zipped (`zip -9`) | 28.3 MB (28 323 978 B) | **28.4 MB (28 435 170 B)** | +111 192 B (+0.39 %) |
| Files (214 in both) | — | — | only `App.framework/App` (the Dart AOT code) changed: +264 192 B (17 470 032 B); every other file the same size |

**The Noto fonts delta is 0 against S4:** the 13 families (2.69 MB with their licences) were already in
the S4 candidate, which carried the S5 work in progress (N-S4R-1, measured there as +2.7 MB over S3,
inside V2-216's 8 MB budget). S5 over S3 is therefore about +5.6 MB on disk / +2.37 MB zipped in all
(S4 tools + S5), of which 2.7 MB are the fonts and about 0.26 MB the S5 Dart finished since S4.

### Install and smoke on the iOS Simulator (iPhone 17 Pro, iOS 26.5)

Debug simulator build of the same tree and defines (`flutter build ios --simulator --debug`, Xcode build
61.2 s, 1 min 13 s in all; release can't run on a simulator), installed **over** the owner's Danaview on
the owner's booted iPhone 17 Pro (`03808BF6`) with the `run_s5_e2e_ios.sh` procedure by hand: the
installed `Runner.app`, its data container (522 MB) and its App Group container copied aside first;
afterwards the copy reinstalled, the data and App Group put back (`rsync --delete`) and the preferences
imported. **Restore check: binary, data (without `SplashBoard`) and App Group identical to the copies**;
the copies were then deleted. No simulator booted, shut down or erased; the iPad was not touched; the
owner's other app session on the device was left alone. Inputs, placed in the app's Documents folder only
(wiped by the restore): the OFL `BebasNeue-Regular.ttf` fixture and the `styles.vtt` v2 fixture of
`danaview_editor_core`. Driven by hand, every system sheet real (unlike S5-Q's E2E, which used the
picker seam):

| Step | Result |
|---|---|
| Launch | pass: the owner's Library (Home, Videos, Photos, Documents; Library, Editor, More bar); no prompt, no error |
| More › Licences | pass: the 13 "Noto Sans … (video editor script font)" entries, one licence each (D-S5W-3 holds in the release defines); the curated "(video editor content font)" entries as before |
| More › Settings › Video editor | pass: Auto captions section with its on-device note; **Fonts** section "Imported fonts", "0 of 200 fonts", Import font…, empty-state line |
| Import font… (real system document picker, On My iPhone › Danaview) | pass: the picker lists the `.ttf`; the rights reminder "Import this font?" names "Bebas Neue"; Import → "Bebas Neue imported", "1 of 200 fonts", the row with its preview; on disk `<support>/danaview/editor/fonts/<sha256>.ttf` + `index.json` (`usr_08e4623805102d81`, no path stored); the picked file unchanged |
| Editor tab | pass: the Edit hub (Video: New project and the owner's project; Photo; Document); no AI Studio entry |
| Owner's project › Captions | pass: empty state with Add subtitle track, Auto captions, Import SRT or VTT |
| Import SRT or VTT (real picker) › `styles.vtt` | pass: "Found 3 captions in styles.vtt · WebVTT", the v2 mapping note "Styles kept on 3 captions: underline, colour, highlight.", New track; Import → "Imported 3 captions", lane "styles" with 3 cues (see O-S5R-1 for the summary's wording) |
| Track menu | pass: Add subtitle track, Auto captions, Import / Export SRT or VTT, **Karaoke…**, **Remove all emojis…**, **Review emojis…**, Shift selected captions…, Select all on this lane; no AI row |
| Karaoke… | pass: Mode Off / Progressive / Fill, highlight colour #FFD400, background and outline rows, "Word timings: 0 timed, 0 estimated, 3 without timings", Estimate missing timings, preview with Loop this caption |
| Style section | pass: "Preset: None · Presets…" row; font picker v2 (search, Import font…, All / Favourites / Recent / Imported, script chips); Imported → Bebas Neue → "Font: Bebas Neue" |
| Caption presets sheet | pass: Built-in grid (YouTube classic, TikTok bold, Karaoke, Cinema, Minimal) with live previews, My presets with "Save current style as preset" |
| Rule 30 | pass: of the session's 1 518 `Runner` log lines, the only one naming a test file is iOS's own file coordination (`com.apple.foundation.filecoordination`); no cue text, font or file name from Flutter or the app |

Not repeated (lean QA; S5-Q's E2E ran them on this device 30 minutes earlier with the real engine and
Whisper): auto captions with word timings, the rich editor, timing tools, export with the karaoke burn-in,
reopening projects, the missing-font banner. Not done: the flag-off build (S5-W's flag-off tests), the
Share Extension (unchanged since S3-R), VoiceOver. Device smoke of a signed build (iPhone 12, iPhone 7
iOS 15.8, iPhone 8 iOS 16.7): deferred: no device available.

### Android candidate

Windows / Android lane: **pending** (owner priority 2026-11-22: iOS first; does not block the iOS
candidate). The S5 Android half of S5-Q (§7: SAF font pick, Auto Backup exclusion of
`files/danaview/editor/{fonts,presets}`) is pending as well.

### Release checklist (S5)

| # | Item | Owner | Status |
|---|---|---|---|
| 1 | Gate: S5-Q Mac half green; Android half | S5-Q; Windows | **Mac green** (§Slice QA); Android half pending Windows (§7), does not block iOS |
| 2 | Version `1.0.0+1` (never bumped) | S5-R | **done** (in the tree) |
| 3 | iOS release build with the S1–S5 flag set (AI Studio, Photo editor, Beauty off), Info.plist, document types, appex, privacy manifests, min-OS, `NEWLAPACK`, Noto set, size | S5-R | **done** (above) |
| 4 | Simulator install and smoke, owner app data kept | S5-R | **done** (debug build, iPhone 17 Pro, restore verified) |
| 5 | Which tree to sign (S4 item 5): this candidate is the S5-gated tree (`9aff2461`) with no uncommitted product code, so it can stand in for the S4 candidate too; or rebuild the command above on the commit the lead names | **owner** / lead | open (recommend this tree) |
| 6 | Signing: two App IDs with the App Group `group.com.vecvel.danaview` (`ios/fastlane/SHARE_EXTENSION.md`), S1 §Signing commands with `DANAVIEW_EDITOR`, `DANAVIEW_AUTO_CAPTIONS`, `DANAVIEW_FILES_HOME` on; check both signed entitlements; fastlane still blocked by FIX-S1R-1 (no dart-defines in the lanes) | **owner** | open |
| 7 | Rebuild `WhisperCore.xcframework` under Xcode 27.2 before the signed build (`build_ios_xcframework.sh --if-missing`; N-S4R-2) | **owner** / ENG | open, low |
| 8 | Device smoke incl. a font import from Files and a karaoke export on iOS 15–17, VoiceOver on the S5 sheets, the AIS-39 budgets | owner / lab | deferred: no device available |
| 9 | Upload (internal until the owner's go); privacy report from the signed archive (manifests unchanged since S4; no data collected) | **owner** | open |
| 10 | `legalEffectiveDate` (still `11 October 2026`); the owner's review of the S4 and S5 privacy and terms wording (§Wiring "Privacy policy, terms and licences"); the hosted privacy page regenerated from a flag-on build | **owner** | open |
| 11 | Store answers: App Privacy unchanged ("Data Not Collected"); Play Data safety unchanged; optional App Review line for imported fonts (§Wiring "Store-answer deltas"); export compliance unchanged | **owner** | open |
| 12 | Reconcile ARCH V2-04 / V2-221 (rich subtitles unflagged under `DANAVIEW_EDITOR`) with BUILD_PLAN §1A (behind `DANAVIEW_AUTO_CAPTIONS`; the code follows §1A) | lead (D-S5W-5) | open |
| 13 | Android release build and emulator smoke | Windows lane | pending |
| 14 | `macos/Podfile.lock` checksums (D-S4W-6) at the next macOS `pod install` | macOS build owner | open, low |

### Notes (S5-R)

- **O-S5R-1** (low, AIS-21): with the flag on, the import summary of a styled VTT shows both 1.1's note
  "Removed 14 formatting tags (colour, font or position). Italic and bold were kept." and AIS-21's
  "Styles kept on 3 captions: underline, colour, highlight.", which contradict each other on colour and
  underline (`subtitle_io.dart` shows `strippedTags` next to `_mappingNotes`). With the mapping on, the
  stripped-tags note should count only the tags that were really dropped, or name only those. Copy only;
  the import itself mapped the styles correctly.
- N-S4R-1 is closed by this candidate: the S5 code that the S4 candidate carried unflagged by ARCH's
  reading is now finished, QA'd (S5-Q) and wired behind `DANAVIEW_AUTO_CAPTIONS` (S5-W).
- N-S4R-2 (Whisper stamp), N-S4R-3 (two size formatters), S4-Q2-1 (View options scroll), FIX-S5Q-2,
  O-S5Q-1, O-S5Q-2 and D-S5W-5…8: unchanged, as in their sections.

**S5-R Mac verdict: green as a build and packaging candidate.** The iOS candidate (`1.0.0+1`, S1–S5
flags, AI Studio / Photo editor / Beauty off) builds in release with all five document types, the
embedded Share Extension and the unchanged privacy manifests, passes the 15.0 min-OS and `NEWLAPACK`
checks, grows 260 KB on disk / 111 KB zipped over S4 (the Noto fonts were already in S4: delta 0), and
smokes green on the owner's iPhone 17 Pro simulator through the real system pickers (licences, Settings ›
Fonts with a real font import, Edit hub without AI, SRT/VTT v2 import, karaoke, emoji rows, font picker v2,
presets, rule 30) with the owner's app and data restored exactly. Not signed or uploaded. Open for the
owner: which tree to sign (recommend this one), signing with the App Group, the Whisper rebuild, the legal
date and wording, the store answers and upload; Android is the Windows lane.
