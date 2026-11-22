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
