# S4 · Documents: PDF tools: gate report

Slice S4 of 1.2.0 (BUILD_PLAN v1.2 §1A). The gate has three tickets: S4-W (wiring and legal,
§Wiring below), S4-Q (slice QA, the sections it adds below §Wiring) and S4-R (release candidate).
S4-W edits only §Wiring.

## Wiring

Ticket **S4-W**, Mac lane, branch `s4-w` from `v1.2-wip` (every S4 Mac half: HOM-28, HOM-29,
HOM-30, HOM-31; Android HOM-28A and HOM-31A merged), 2026-10-30. No feature work: the S4 tools
were wired by their own tickets behind `DANAVIEW_FILES_HOME` (default false, never flipped in
code); S4-W audits that wiring from the app root, fixes the one entry point that was not reached,
adds the slice's privacy, terms and licence text, the store-answer deltas, and fixes the iOS
output-ownership bug the Windows lane reported. Integration rights: the slice's share of INT-103
(app root) and of INT-106 (privacy and terms).

### Files

| File | Change |
|---|---|
| `lib/wiring/files_home_wiring.dart` (`// EXTENDED: S4-W`) | **Fix:** the selection bar's file group was always `fileSelectionGroup` (no Merge into PDF), so the multi-select "Merge into PDF" that HOM-28 wired (`mergeIntoPdfHandlerProvider`) was never offered. `selectionActionGroupsProvider` now watches the handler and uses `fileSelectionGroupMerging` (`fileSelectionGroupWith(canMerge: true)`, one instance) once merge is wired; otherwise the S2 list exactly |
| `lib/wiring/documents_wiring.dart` (`// EXTENDED: S4-W`) | `documentViewerSetupFor(…, pdfView:)`: the PDF viewer's native view as a test seam (no behaviour change) |
| `packages/danaview_features/lib/src/more/legal_texts.dart` (`// EXTENDED: S4-W`) | S4 privacy and terms text, only in builds with the flag (below); the S3 terms sentence now reads "viewing never changes them" so it stays true next to Replace |
| `packages/danaview_features/lib/src/more/danaview_licenses_screen.dart` (`// EXTENDED: S4-W`) | PdfBox-Android's entry names the PDF tools and carries Apache PDFBox's NOTICE; Bouncy Castle's use names protected tool results |
| `android/app/src/main/res/xml/danaview_backup_rules.xml`, `danaview_data_extraction_rules.xml` (`EXTENDED: S4-W`) | `<exclude domain="file" path="signatures"/>` in Auto Backup (API ≤ 30), cloud backup and device transfer (API 31+): the saved signatures (`filesDir/signatures`) are never backed up, as the privacy text says (HOM-30A's contract item, done here so the text is true on every platform before Android signs) |
| `packages/danaview_editor_core/test/store/gc/backup_rules_test.dart` (`EXTENDED: S4-W`) | CORE-28's full rule list gains the signatures rule (6 → 8 file rules in the API 31+ file) |
| `packages/danaview_pdf/darwin/Resources/PrivacyInfo.xcprivacy` (new), `danaview_pdf.podspec`, `ios/Podfile.lock` | **Store fix:** the pod had no privacy manifest while the S4 tools call required-reason APIs (`attributesOfItem`: file timestamp C617.1; `volumeAvailableCapacity`: disk space E174.1). Bundled as `danaview_pdf_privacy`, as FIX-S2R-1 did for `danaview_library_native`; the iOS lock's checksum follows the podspec (`macos/Podfile.lock` was already stale for both pods and is left to the next macOS `pod install`) |
| `packages/danaview_pdf/darwin/Classes/Tools/PdfNewFiles.swift` (new), `Tools/PdfPageToolsCore.swift`, `Annotate/PdfAnnotateCore.swift`, `Compress/PdfCompressCore.swift` (`EXTENDED: S4-W`) | **iOS fix** (Windows lane report): outputs are created exclusively and only the job's own files are deleted (below) |
| `packages/danaview_pdf/darwin/Tests/Tools/Core/PdfOutputOwnershipTests.swift` (new), `Tests/Compress/PdfCompressCoreTests.swift`, `Tests/Viewer/run_xctests.sh`, `Tests/Compress/run_compress_xctests.sh` | XCTests of the fix; the runners compile the new helper |
| `test/v12/wiring/s4_wiring_test.dart`, `test/v12/legal/s4_pdf_tools_text_test.dart` (new) | Gate tests |

### What is wired (flag on)

Every entry point appears only where the platform's `danaview_pdf` reports the tool
(`PdfDocuments.capabilities().tools` for the viewer and Compress, `PdfPageTools.supported()` for
the handlers; the same native list). **Android today** reports merge, split, reorder, rotate,
deletePages (HOM-28A) and compress (HOM-31A); `PdfAnnotator.supported` and `PdfSigner.supported`
are still empty, so Annotate, Sign, "Sign…" and the Settings rows stay hidden there until HOM-29A /
HOM-30A report them. Windows and Linux have no `danaview_pdf`: no tools, PDFs open on the file card.

| S4 surface | Where it is reached | iOS / macOS | Android now | Android + 29A/30A | Windows / Linux | Status |
|---|---|---|---|---|---|---|
| Viewer: Organise pages | `openDocumentViewer` → `withPdfTools` → `PdfToolsScope`; top bar `pdf-viewer-organise` (`canOrganise`) | shown | shown | shown | — | done |
| Viewer: Annotate | top bar `pdf-viewer-annotate` (engine `annotate` + tool reported) | shown | hidden | shown | — | done |
| Viewer: Sign | top bar `pdf-viewer-sign` ("Sign…" in the menu under 360 pt) | shown | hidden | shown | — | done |
| Viewer: Merge with… | viewer menu (merge reported and the library picker) | shown | shown | shown | — | done |
| Viewer: Compress… | viewer menu (`documentViewerSetupFor(compress: pdfCompressLauncher)`) | shown | shown | shown | — | done |
| File menu: Organise pages, Merge with… | `pdfPageToolsHandlerProvider` (`canOrganise` + merge) | shown | shown | shown | — | done |
| File menu: Compress… | `compressPdfHandlerProvider` (`pdfCapabilitiesProvider` lists compress) | shown | shown | shown | — | done |
| File menu: Sign… | `signPdfHandlerProvider` (opens the viewer in sign mode) | shown | hidden | shown | — | done |
| Multi-select: Merge into PDF | `selectionActionGroupsProvider` → `fileSelectionGroupMerging` (PDFs and photos, 2+) | shown | shown | shown | — | **fixed in S4-W** (was never offered) |
| Settings › Privacy: saved signatures | `appSettingsSectionsFor` → `SavedSignaturesPrivacyRows` (store wired and sign reported) | shown | hidden | shown | — | done |
| Saved-signature store | `signatureStoreProvider` = `FileSignatureStore` in `<app support>/signatures` (beside the library root, backup-excluded through `NativeBackupFlags` on Apple, the backup rules on Android) | yes | yes (unused until 30A) | yes | none | done |

Providers checked: `pdfToolsEngineProvider`, `pdfToolsSupportedProvider`, `pdfToolsEnvironmentProvider`,
`signatureStoreProvider`, `signaturePhotoPickerProvider` (`pdf_tools_wiring.dart`);
`pdfCapabilitiesProvider`, `pdfCompressEngineProvider`, `documentViewerSetupProvider`
(`documents_wiring.dart`); the four handler providers of `danaview_features`. All are composed by
`documentsOverrides` → `pdfToolsOverrides` inside `filesHomeOverrides`, so `lib/main.dart` needs
nothing new.

**Features barrel and `implementation_imports`:** as S2/S3 (D-6 below): the wiring files and the
gate tests reach the S4 providers through their `lib/src/` entry files with
`// ignore_for_file: implementation_imports`; the features barrel stays unchanged (INT-101).
`danaview_pdf` stays out of `danaview_features` (rule 23; `test/architecture` green).

### Flag set of the S4 build

- S4-R passes `--dart-define=DANAVIEW_FILES_HOME=true` plus the v1.1 release defines
  (`DANAVIEW_EDITOR`, `DANAVIEW_AUTO_CAPTIONS`); `DANAVIEW_PHOTO_EDITOR`, `DANAVIEW_BEAUTY`,
  `DANAVIEW_AI_STUDIO` stay off. S4 adds no flag: the PDF tools ride on `DANAVIEW_FILES_HOME`
  and on each platform's reported tools. Version stays **`1.0.0+1`**; FIX-S1R-1 (no dart-defines
  in the fastlane lanes) still applies.
- With the flag off the S4 Dart side is absent (`s4_wiring_test` "flag off": no override on any
  platform, every handler null, the selection bar has only the media group, no tools scope, no
  Settings rows). The native tools are in every build (the `danaview_pdf` plugin since S3), but
  nothing calls them without the flag.

### Privacy policy, terms and licences

`legal_texts.dart` gets four constant blocks that join the documents through
`if (FeatureFlags.filesHome)`, right after the S3 blocks:

- **What Danaview stores on your device** (`pdfToolsStoredBullets`): *Saved signatures* — a picture
  only on this device, in the app's private storage, not in the Danaview folders, not shown in
  other apps, not in backups and not moved to a new device; up to 10; delete one while signing or
  all in Settings › Privacy; a picked photo is only used to make the picture and then deleted.
- **Files and permissions** (`pdfToolsPermissionBullets`): *PDF tools* — Organise pages, Merge,
  Annotate, Sign and Compress run entirely on the device and upload nothing; results are new files
  next to the original (Imported for files from elsewhere), the original never changed; only Replace
  for a Danaview folder PDF overwrites it; a signature is a picture, not a certificate-based digital
  signature; a signature photo comes through the system photo picker (the file picker on Mac).
- **Your choices** (`pdfToolsChoiceBullets`): delete saved signatures while signing or all in
  Settings › Privacy.
- **Terms of Use:** new section "PDF tools and signatures" after "Documents" (new files unless
  Replace; a visual signature, Danaview doesn't verify who signed; sign only what you may sign).
  The S3 "Documents" sentence now says "viewing never changes them".
- No host is named and none is added (ARCH v1.2 §9.1: the tools are offline). `legalEffectiveDate`
  stays with the owner at S4-R.
- **Licences:** PdfBox-Android (Apache-2.0, FIX-S3Q-A2) is confirmed on the licences screen in
  every build (the plugin ships in every Android build since S3); S4-W adds its use by the PDF
  tools and **Apache PDFBox's NOTICE** (Apache-2.0 §4 d; text from PdfBox-Android's `NOTICE.txt`,
  plus the AAR's Liberation Sans OFL font and Adobe resources, as `LICENSE-THIRD-PARTY.md` lists
  them). Bouncy Castle (MIT) stays. **Signature fonts:** Caveat, Pacifico and Playfair Display are
  the bundled OFL content fonts of `danaview_editor_fonts`; `registerAppLicenses` already registers
  their OFL text in every build ("<family> (video editor content font)"), so no new entry is
  needed. Nothing new is downloaded (typed signatures use bundled fonts only).

### Store-answer deltas (for S4-R and AIS-41)

| Store item | S4 delta |
|---|---|
| App Store App Privacy | Unchanged: "Data Not Collected". No new data type: PDFs are processed and saved on the device; saved signatures are images in app-private storage, never sent anywhere |
| Privacy manifests | **New:** `danaview_pdf` bundles `PrivacyInfo.xcprivacy` (file timestamp C617.1, disk space E174.1; no tracking, no collected data). The app's `ios/Runner/PrivacyInfo.xcprivacy` already declares both categories. Check inside the S4-R `Runner.app` (`danaview_pdf_privacy.bundle`) |
| App Store review note | Add: "PDF tools (organise pages, merge, annotate, sign, compress) run on the device and save new files. Signatures are images placed on the page (not certificate-based digital signatures) and are stored only on the device, excluded from backups." |
| Export compliance | Unchanged from S3 (owner to confirm at S4-R): an encrypted PDF's tool result is written encrypted with the user's own password through PDFKit / PdfBox-Android's standard PDF security; Danaview adds no cryptography of its own |
| Google Play Data safety | Unchanged: no data collected or shared |
| Google Play permissions | None added by S4 (the signature photo comes through the photo picker) |
| Android backup | `files/signatures` excluded from Auto Backup, cloud backup and device transfer |

### iOS fix: the PDF tools delete only files they created (Windows lane report)

`PdfPageToolsCore.write` checked "output exists" late and threw, and `writingNewFiles` then
deleted every output path it was given; compress wrote with `.withoutOverwriting` and removed
`outPath` on any failure. In a race (another writer's file appearing at the output path after the
early check) that deleted someone else's file. Now (as Android: `createNewFile()` + `Outputs.created`):

- `PdfNewFiles` (`Classes/Tools/PdfNewFiles.swift`) claims each output with `open(O_CREAT | O_EXCL |
  O_RDONLY)` before anything is written (no source is opened for writing: rule 27 holds), records
  it, and deletes only claimed paths; an existing file fails with `invalidArgument` "output exists"
  and is never touched.
- `writingNewFiles { files in … }` and `write(…, files:)` (merge, split, organise, annotate and
  sign through it) delete only `files.created` on cancel or failure; split removes its own earlier
  parts and leaves the raced path alone. Compress claims `outPath`, then writes into its own file.
- XCTests (`PdfOutputOwnershipTests`, 6; `testAFileThatAppearsAtTheOutputIsNeverDeleted` in
  compress): the claim helper; a file that appears right before the write of merge, organise,
  split's second part, annotate and burn-in sign, and compress keeps its bytes and the job fails
  `invalidArgument`; a normal write still produces the file (PDFKit writes over its own claim).
  Run against the old cores (a scratch copy), the race tests fail: the other file is deleted
  (merge, organise, annotate, sign, compress; compress also answered `ioError`).

### Tests (S4-W)

`test/v12/wiring/s4_wiring_test.dart` (8 tests, green plain and with
`--dart-define=DANAVIEW_FILES_HOME=true`): the app root's own composition (`filesHomeOverrides` for
the platform over an in-process HOM-17 fixture library), with only the platform leaves faked
(engines, saved-signature store, the PDF view):

- flag off: no S4 override from `documentsOverrides` / `pdfToolsOverrides` on any platform,
  `filesHomeOverrides` off, Settings unchanged; every handler, engine, store and environment null,
  the selection bar only the media group, no tools scope around a viewer;
- flag on, six capability sets (iOS, macOS, Android now, Android + HOM-29A/30A, Windows, Linux): the
  real composition has the engine, compress engine and the signature store (at
  `<support>/signatures`) exactly on iOS, macOS and Android; then, per set, the Settings rows, the
  four handlers, the selection bar's Merge into PDF (a PDF and a photo), the PDF file menu
  (Organise pages, Merge with…, Compress…, Sign…), and the opened viewer (Organise pages, Annotate,
  Sign in the top bar; Merge with…, Compress… in the menu; no PDF viewer and the file card on
  Windows and Linux) follow the reported tools. With the selection-bar fix reverted, the four
  iOS/macOS/Android cases fail.

`test/v12/legal/s4_pdf_tools_text_test.dart` (7 tests, green plain and with the flag): content of
every block, no host, the S3 sentence, the blocks are in the policy and the terms exactly when the
build has the flag in the expected sections, the Android rules exclude `signatures` in all three
places, PdfBox-Android's entry has Apache-2.0, the NOTICE and the tools, and the signature fonts are
bundled OFL content fonts.

XCTests: `Tests/Viewer/run_xctests.sh macos` (all core and glue tests incl. the 6 ownership tests),
`ios-typecheck`, `ios-sim` on the **iPhone 17** simulator (booted for the run and shut down after),
`Tests/Compress/run_compress_xctests.sh macos` and `ios` on the same simulator (10 tests): macOS 79,
iOS Simulator 58 and compress 10 + 10, all green. (A first `ios-sim` run under load missed
`testFirstPageOf200PageFileWithin500ms`'s 500 ms budget, 887 ms, and one lost the test runner;
the re-run on a fully booted simulator passed every test.)

Also run green: `test/v12/wiring/` (S1 plain only, as before; S2, S3, S4 tickets' tests plain and with
the flag), `test/v12/legal/`, `test/editor_entry/legal_texts_test.dart`,
`test/editor_entry/licenses_screen_test.dart`, `test/privacy_policy_host_test.dart`,
`test/architecture/dependency_rules_test.dart`, `test/v12/file_actions`, `test/v12/selection`,
`test/v12/library_storage`, `packages/danaview_editor_core/test/store/gc/backup_rules_test.dart`,
`scripts/ci/v12/home_preservation.sh`; `flutter analyze` clean.

### Defects and open items

| # | Item | Owner | Status |
|---|---|---|---|
| D-S4W-1 | The multi-select bar never offered "Merge into PDF" (the app used `fileSelectionGroup`, HOM-28 wired only the handler) | S4-W | fixed in S4-W |
| D-S4W-2 | `danaview_pdf` had no privacy manifest although the S4 tools use required-reason APIs (would block an App Store upload, as FIX-S2R-1 did) | S4-W | fixed in S4-W; verify the bundle in the S4-R `Runner.app` |
| D-S4W-3 | The PDF tools on iOS / macOS could delete a file that appeared at an output path (Windows lane report) | S4-W | fixed in S4-W (XCTests) |
| D-S4W-4 | Android annotate / sign: the viewer's Annotate and Sign, "Sign…" and the Settings rows appear on Android only once HOM-29A / HOM-30A report the tools; the wiring is ready and tested with that capability set | HOM-29A, HOM-30A (Windows) | open (by design) |
| D-S4W-5 | HOM-30A's contract asked for the `signatures` backup exclusion; S4-W added it to both rule files, so HOM-30A must not add it again | HOM-30A | done here; note to Windows |
| D-S4W-6 | `macos/Podfile.lock` checksums of `danaview_pdf` and `danaview_library_native` are stale (both predate their podspec changes); the next macOS `pod install` refreshes them | macOS build owner | open, low |
| D-S4W-7 | The licences screen lists the signature fonts as "(video editor content font)"; they are now also used by Sign. Correct but could name both uses | UX-30 / INT-106 | open, low |
| D-6 (S2) | The features barrel still exports none of the Files & Media Home surfaces; the wiring files use `implementation_imports` | INT-101 (barrel) | open, low |
| — | `legalEffectiveDate`, the owner's review of the S4 wording, the App Store review note, regenerating the hosted privacy page from a build with the flag | S4-R with the owner | open |
| — | For S4-Q: drive every surface of the table above on the iOS Simulator (flag on and off) and on the Android Emulator (HOM-28A/31A surfaces now; annotate and sign after 29A/30A), the multi-select Merge into PDF end to end, Settings › Privacy rows with real saved signatures, a backup check that `signatures/` is excluded (iOS flag, `bmgr` on Android) | S4-Q | open |

## Slice QA

Ticket **S4-Q**, Mac half, on `v1.2-wip`, 2026-11-22, 21:00–21:40. Tree: `b1dd99ae` (the S4 feature
tickets, S4-W and S4-Q's earlier E2E and matrix files). Owner's lean-QA rule (2026-11-22): **one**
focused iOS pass of the S4 features (the S4 E2E with the flag, the S4 matrix, the S4 packages' tests,
`home_preservation.sh`); no v1.1 full-suite batches, no repeated runs. Every simulator step ran on the
owner's booted **iPhone 17 Pro** (iOS 26.5, `03808BF6`); no other simulator was booted, the iPad Pro 13
was not touched. QA changed no product code; defects below are FIX tickets. The Android Emulator half
runs on the Windows laptop (**pending: Windows**, does not block the iOS gate).

**Gate verdict (Mac half), after S4-FIX and the S4-Q2 re-check (§10): green.** The first pass below
was red:

**First pass (2026-11-22, 21:00): red** on two blocking defects. Everything S4 does with a PDF works on the
simulator and reads back correctly with a second PDF reader: organise, extract, split, Replace, merge,
annotate, sign, compress, password PDFs, saved signatures, originals untouched, no network. Blocking:
the PDF viewer's top bar overflows on every iPhone narrower than 412 pt, the owner's iPhone 17 Pro
(402 pt) included, and at 280 pt the options menu is pushed off the screen (FIX-S4Q-1). And a PDF can't
be picked in the multi-select bar, so "Merge into PDF" from a selection only starts from photos
(FIX-S4Q-2). Low: FIX-S4Q-3 and FIX-S4Q-4.

### 1. S4 packages and suites

| Package / suite | Command | Analyze | Tests |
|---|---|---|---|
| `danaview_pdf` (Dart side of HOM-28…31: page tools, annotate, sign stamps, compress) | `flutter analyze --fatal-infos && flutter test -j 1` | clean | **40 pass** |
| `danaview_documents` PDF tools (organiser, annotate, sign, compress, viewer) | `flutter analyze --fatal-infos`; `flutter test -j 1 test/pdf` | clean | **167 pass** |
| Root S4 wiring and legal: `test/v12/wiring/s4_{wiring,pdf_tools_wiring,compress_wiring,annotate_wiring,sign_wiring}_test.dart`, `test/v12/legal/s4_pdf_tools_text_test.dart` | `flutter test -j 1`, plain and `--dart-define=DANAVIEW_FILES_HOME=true` | — | **33 pass; 33 pass** |
| S4-Q matrix `test/v12/s4_qa/s4_matrix_test.dart` (§5) | same, plain and with the flag | clean | **11 pass; 11 pass** (FIX-S4Q-1 reported, not failed, as the file documents) |
| HOM-15 preservation suite | `scripts/ci/v12/home_preservation.sh -j 1` (flag off and on inside) | — | **403 pass** |
| Analyze of S4-Q's files | `flutter analyze --fatal-infos integration_test/v12/s4 test/v12/s4_qa` | clean | — |

Not re-run (lean QA): the native XCTests (S4-W ran them green on 2026-10-30: macOS 79, iOS Simulator 58,
compress 10 + 10; no native S4 code changed since), the other `test/v12` directories, the v1.1 suites.

### 2. S4 E2E on the iOS Simulator (iPhone 17 Pro, iOS 26.5)

`integration_test/v12/s4/s4_pdf_tools_test.dart` (`// OWNER: S4-Q`) with documents generated by
`integration_test/v12/s4/tool/make_s4_docs.sh` into `build/e2e/s4_docs/` (a 6-page two-column report
with embedded fonts and a picture, a 4-page phone scan through Pillow, a 2-page form with fields and
annotations, a 3-page password PDF, HOM-27's committed 200-page and 3-page partner fixtures, a photo
and a signature photo; nothing downloaded). It boots the app as `lib/main.dart` does (real router,
`filesHomeOverrides` → `documentsOverrides` → `pdfToolsOverrides`, real PDFKit, library, import queue,
saved-signature store and backup flag); only system UI and native touches go through seams (file
header).

**Running it on the owner's device without losing the app.** `flutter test` uninstalls the app when it
ends, and the scenario works in the app's real storage (it empties the saved signatures). `e2e_ios.sh`
/ `e2e_host.sh` have no way to pass `--no-uninstall`, and the scenario needs no host driver, so it ran
with `flutter test … -d 03808BF6… --no-uninstall` and the defines `DANAVIEW_FILES_HOME=true`,
`DANAVIEW_EDITOR=true`, `DANAVIEW_AUTO_CAPTIONS=true`, `DV_S4_DOCS`, `DV_S4_OUT`. Before it, the
installed `Runner.app`, the data container (522 MB, 62 files), the App Group container and the
preferences were copied aside; after it, the app was terminated, the copied `Runner.app` reinstalled
(executable SHA-1 equal to the copy), the data and App Group contents put back (`diff -r` identical)
and the preferences re-imported through cfprefsd (same four keys). The owner's `flutter run` session
lost its connection (accepted). The procedure is now `integration_test/v12/s4/tool/run_s4_e2e_ios.sh`
(new) and the test's header points to it. Without a host driver there are no evidence screenshots.

**Result: 1 test, failed on one blocking finding (FIX-S4Q-2); every other step passed.** 21:07–21:13
(Xcode build 46 s, scenario 3 min 58 s).

| Step | Result |
|---|---|
| Tools the platform reports | annotate, compress, deletePages, merge, reorder, rotate, sign, split |
| Import "From Files" into Imported: 6 PDFs and 2 photos, copies byte-equal | pass |
| Organise from the viewer: rotate 2, a long-press drag of page 4 to the front, delete 1, Save as new | pass: `s4_report (edited).pdf`, 5 pages, rotations [90, 90, 0, 0, 0], text and picture kept, 1 468 ms |
| Extract pages 2–3; Split by ranges 1–2, 3–6; Split every 4 pages | pass: 2 pages 752 ms; 2 + 4 pages 684 ms; 4 + 2 pages |
| 200-page organise (rotate all, delete 1) | pass: 199 pages, all 199 tokens extractable, 5 029 ms incl. the save choice. Cancel landed after the save finished (cancel shown by merge, below) |
| Replace (Danaview folder file) / a file from outside the library | pass: same entry, name and folder, bytes rewritten, no new entry / no Replace offered, result in Imported, source untouched |
| Merge with… (viewer): report + partner + photo | pass: 10 pages, text kept, 1 006 ms |
| Cancel during a 406-page merge | pass: no entry, tools' staging empty |
| PDF file menu S4 entries | pass: Organise pages, Merge with…, Compress…, Sign…; Organise opens from it |
| Multi-select Merge into PDF | **fail (FIX-S4Q-2):** a long-press on a Documents row starts no selection; from two photos the bar's Merge into PDF + Add files (the form) gives 4 pages, text kept, 758 ms |
| Compress (sizes below) | pass; High on the scan says "not smaller" (FIX-S4Q-3); the 11 KB text PDF saves a copy 14 B smaller (FIX-S4Q-4); Cancel landed after the run finished |
| Annotate the form: highlight, underline, strike-through on real search-hit line rects, ink ×2, a text box, eraser, select + Delete, Undo / Redo; discard prompt (Cancel keeps, Discard leaves no file); Save | pass: `s4_form (annotated).pdf` keeps its 2 fields and its own annotations and adds Highlight, Underline, StrikeOut, 2 Ink, FreeText; 1 319 ms |
| Sign the report: drawn (page 1, moved and resized), typed (page 2), imported photo (page 5); Save | pass: 3 stamps burned in (no Stamp annotation, text still text), 1 728 ms |
| Password PDF unlocked in the viewer: organise, compress, merge | pass: all three outputs encrypted (locked without the password, open with it, text kept); merge 6 pages |
| Saved signatures | pass: 3 PNGs in `<app support>/signatures`, the folder `isExcludedFromBackup` (the files' own flag is false: on iOS a folder's exclusion covers its contents); still 3 after closing and reopening the app's world; Settings › Privacy "3 saved on this device" → Delete all → "None saved", PNGs deleted |
| Originals | pass: 8 host files and 7 library copies unchanged (bytes and timestamps; the partner was replaced on purpose) |
| Tools' staging folder | pass: nothing left in `<import staging>/pdf_tools` |
| Network | pass: no `HttpClient` created |

**Compress on the generated documents** (iPhone 17 Pro simulator, debug build):

| Document | Before | High | Medium | Small |
|---|---|---|---|---|
| Phone scan, 4 pages, Pillow JPEG q90 at 200 dpi | 2 173 927 B | not smaller, no file | 837 403 B (−61.5 %), 1 156 ms | 379 180 B (−82.6 %), 1 102 ms |
| Report, 6 pages, embedded fonts + one picture | 2 230 790 B | — | 153 220 B (−93.1 %), 695 ms | — |
| 200-page text file | 281 010 B | — | not smaller, no file, 534 ms | — |
| Small text PDF (the replaced partner) | 11 041 B | — | 11 027 B (−0.1 %), a file saved, 557 ms | — |

**Second reader** (poppler, not PDFKit): `python3 integration_test/v12/s4/tool/check_s4_outputs.py
build/e2e/s4_out/iphone17pro build/e2e/s4_docs`: **ALL PASS (12 files)**: page counts, rotations,
every page token in `pdftotext`, annotation subtypes (and no `/Stamp` in the signed copy), the pixels of
each signature rectangle changed against the original page (mean diff 17.5 / 53.9 / 12.3) and the
header strip unchanged, encrypted outputs unreadable without the password, compressed sizes below the
input.

Not done in this lean pass: the flag-off run on the simulator (the S4-W and S4-Q Dart tests run flag
off, §1, and the test file has the flag-off case for the next run), the iPad (left alone), the manual
finger checks on the simulator (real ink, a long-press text selection, dragging a signature by hand),
Apple Pencil and pressure (needs a real iPad), first-page ≤ 500 ms and memory on a device (deferred: no
device available), real third-party PDFs (no downloads; the generated report and scan stand in for an
Office export and a phone scan).

### 3. v1.1 suite

Not re-run (owner, lean QA 2026-11-22). S4 changes nothing outside `DANAVIEW_FILES_HOME` (S4-W's
flag-off tests, §1) and the HOM-15 preservation suite is green (§1).

### 4. Persistence (QA-106 scope for S4)

S4 stores the saved signatures (`<app support>/signatures`, up to 10 PNGs) and new library entries (the
tools' results, HOM-17's store). Shown in §2: the signatures survive closing and reopening the app's
world, are backup-excluded, show in Settings › Privacy and "Delete all" removes the files; results are
ordinary library entries next to the original (Imported for outside files); nothing is left in the tools'
staging folder after a save, a cancel or a failure. iOS device backup / restore: deferred: no device
available.

### 5. Overflow and accessibility (QA-105 scope for S4)

`test/v12/s4_qa/s4_matrix_test.dart` (`// OWNER: S4-Q`): every S4 surface as the app composes it (file
menu, selection bar, viewer top bar and menu, organiser with split sheet, save choice, progress and
discard prompt, merge picker and screen, compress sheet in every state, annotate tools and prompts, sign
sheets and toolbar, Settings › Privacy rows), stand-in native parts, the real signature store in a temp
folder.

| Check | Sizes | Result |
|---|---|---|
| No exception (overflow) on every surface | 280, 375, 768, 1280 px × 0.85, 1.35 | pass except **the viewer's top bar on a PDF with a table of contents: 88 px overflow at 280 px ("View options" off the screen), 37 px at 375 px** (FIX-S4Q-1; reported, `S4Q_STRICT_TOP_BAR=true` fails it). **S4-FIX:** fixed; the matrix now fails any top-bar overflow, **11 pass** (§9) |
| iOS 44 pt targets, labelled targets, text contrast | 375 px × 1.0, 1280 px × 1.35 | pass |
| No text in Flutter's fallback style (S3-Q's check) | 375 px × 1.0 | pass |

VoiceOver on the S4 screens: deferred: no device available.

### 6. Network guard (QA-103 scope for S4)

- S4 adds **no host**. Static scan of `danaview_pdf/lib`, `danaview_pdf/darwin/Classes`,
  `danaview_documents/lib/src/{pdf,signatures}`, `lib/wiring/{pdf_tools,documents}_wiring.dart` for
  `HttpClient`, `package:http`, sockets, `URLSession`, `NSURLConnection`, `Uri.http(s)` and URLs: only
  the pigeon "See also" comments.
- Rule 30 scan of the same paths for `print`, `debugPrint`, `NSLog`, `os_log`, `Logger`: none.
- HttpOverrides spies: no `HttpClient` in the E2E (§2) or the matrix (§5).

### 7. Android Emulator half

Pending: Windows lane (HOM-28A / HOM-31A surfaces now; annotate and sign after HOM-29A / HOM-30A;
`bmgr` check that `files/signatures` is excluded). Does not block the iOS gate.

### 8. Defects (FIX tickets, block the gate unless marked low)

| # | Defect | Evidence | Owner | Status |
|---|---|---|---|---|
| FIX-S4Q-1 | The PDF viewer's top bar (Back, Search, Pages, Contents, Organise pages, Annotate, Sign, View options, 44 pt each) overflows below ~412 pt when the PDF has a table of contents: 37 px on every 375–402 pt iPhone (the owner's iPhone 17 Pro included), 88 px at 280 pt where "View options" (Merge with…, Compress…, Sign…, Open in another app) is off the screen. Only Sign moves to the menu, and only under 360 pt. Fix: move bar actions into the options menu as the width demands, keeping View options visible | §5 matrix lines `S4Q known defect FIX-S4Q-1` | HOM-24's `pdf_viewer.dart`, extended by HOM-28 / 29 / 30 | **fixed (S4-FIX)**, §9; **verified on the iPhone 17 Pro (S4-Q2, §10)** |
| FIX-S4Q-2 | Rows of the All / Documents tabs take no part in the Home selection (HOM-12's `SelectionDragRegion`): a long-press opens nothing, so a PDF can't be selected and the bar's "Merge into PDF" (spec: "select across types"; "Merge into PDF" when only PDFs / images) starts only from photos; PDFs come in through Add files | §2, E2E finding | HOM-18 rows with HOM-12 selection | **fixed (S4-FIX)**, §9; **verified on the iPhone 17 Pro (S4-Q2, §10)** |
| FIX-S4Q-3 | Compress "High quality" on a phone scan (JPEG q90, 200 dpi) says "not smaller" and saves nothing (stage 2 at q0.75 saves < 10 % per image); Medium and Small shrink it 61 % / 83 %. Consider a lower High quality for scans, or the sheet showing High as not useful when its estimate is not smaller | §2 compress table | HOM-31 | **documented behaviour** (lead, S4-FIX round): High keeps image quality on purpose; on an already-compressed scan the sheet says so plainly and saves nothing; Medium / Small are there for scans |
| FIX-S4Q-4 | Compress saves a copy when the result is smaller by any amount: an 11 041 B text PDF gives "Saved" for 14 B (−0.1 %). A minimum saving (e.g. 2 % or 4 KB) should give "already as small" instead | §2 compress table; `pdf_compress_controller.dart` compares `>= before` | HOM-31 | **fixed (S4-FIX)**, §9: kept only when it saves ≥ 5 % and ≥ 4 KB |
| D-S4W-4…7 | As §Wiring | — | as §Wiring | unchanged |

### Files added or changed by S4-Q

| File | Change |
|---|---|
| `integration_test/v12/s4/s4_pdf_tools_test.dart`, `integration_test/v12/s4/tool/{make_s4_docs.sh,make_s4_docs.swift,check_s4_outputs.py}` | S4 E2E, generated documents, second reader (earlier run); the test's header now points to the safe run script |
| `integration_test/v12/s4/tool/run_s4_e2e_ios.sh` (new) | Runs the E2E on the booted device with `--no-uninstall` and puts the installed app, its data, its App Group container and its preferences back afterwards; never boots, shuts down or erases a simulator |
| `test/v12/s4_qa/s4_matrix_test.dart` | Overflow, accessibility and network matrix (earlier run) |

Evidence (not committed): `build/e2e/s4_out/iphone17pro/` (12 result PDFs and `manifest.json`).

### 9. Fixes (S4-FIX)

Ticket **S4-FIX**, Mac lane, on `v1.2-wip`, 2026-11-22: FIX-S4Q-1, FIX-S4Q-2 and FIX-S4Q-4 fixed in
the owning S4 files (lead approval); FIX-S4Q-3 left as documented behaviour (§8). No flag changed,
version `1.0.0+1`, nothing downloaded.

**FIX-S4Q-1: the viewer's top bar fits every width.** `pdf_viewer.dart` builds the bar's actions as one
ordered list (Search, Pages, Contents, Organise pages, Annotate, Sign) and, under a `LayoutBuilder`,
keeps as many in the bar as fit beside the back button, a name at least 64 pt wide, View options and
the host's own buttons (the app's file menu; safe-area insets counted); the rest move, last first, to
the top of View options (each with its icon; a panel shows as selected; "Sign…" keeps its label). View
options and the host's file menu are always in the bar. The old "Sign… under 360 pt" rule is this rule
now. Annotate and Sign mode bars (Back, Undo, Redo, Save) leave out the host's file actions: they act on
the saved file, not on unsaved marks, and at 280 pt @1.35 Save overflowed by 18 px next to them (the
same `Row` as the viewer bar, so S4-Q's matrix saw only the viewer bar's overflow). With the app's file
menu, the bar keeps 1 action at 280 pt, 3 at 375 pt and 4 at 402 pt (iPhone 17 Pro: Search, Pages,
Contents, Organise pages; Annotate and Sign in View options), 5 at 440 pt, all 6 from 476 pt.

**FIX-S4Q-2: documents take part in the Home selection.** `LibraryEntryActions.mediaOf` (the app passes
`mediaItemOfEntry`, `files_home_wiring.dart`) puts the Documents tab's Danaview rows and the All page's
cards into HOM-12's selection: `LibraryEntrySelectionRegion` (in `entry_widgets.dart`) wraps the tab's
scroll view in `SelectionDragRegion`; each row / card is tagged with its index (`MetaData`), so the
region finds the row under the finger by a hit test (lists and the 2-up / adaptive grids alike); a long
press selects (or deselects) the row and dragging extends the range; while selecting, a tap toggles and
opens nothing; a selected row shows its pick number where its menu was and says "selected N". Items are
read only when a long press starts. Linked-folder rows stay read-only and out of the selection. The
region's detector adds no unlabelled semantics node (`excludeFromSemantics`; VoiceOver's
double-tap-and-hold still long-presses a row). The S4 E2E's step 5 now starts from the form's
Documents row and adds the two photos from the Photos tab (Add files only if the row can't be selected).

**FIX-S4Q-4: Compress keeps a copy only when it is worth it.** No spec threshold, so the controller's
rule is: saved bytes ≥ 4 KB **and** ≥ 5 % of the file (`pdfCompressSavingWorthKeeping`); otherwise the
existing "already as small as <preset> can make it. Nothing was saved." with the temporary file deleted.
S4-Q's 11 041 B → 11 027 B is now "not smaller"; the scan's Medium (−61.5 %) and the report (−93 %)
still save.

| File | Change |
|---|---|
| `packages/danaview_documents/lib/src/pdf/viewer/pdf_viewer.dart` (`EXTENDED: S4-FIX`) | FIX-S4Q-1 (above) |
| `packages/danaview_documents/lib/src/pdf/compress/pdf_compress_controller.dart` (`EXTENDED: S4-FIX`) | FIX-S4Q-4 |
| `packages/danaview_features/lib/src/library/filters/entry_widgets.dart` (`EXTENDED: S4-FIX`) | `mediaOf`, `LibraryEntrySelectionRegion`, `libraryEntrySlot`; rows and cards toggle, mark and announce the selection |
| `packages/danaview_features/lib/src/library/tabs/{documents_tab,all_tab}.dart` (`EXTENDED: S4-FIX`) | the region around the scroll view, slots on the rows / cards, `mediaOf` passed on |
| `packages/danaview_features/lib/src/library/selection/selection_gestures.dart` (`EXTENDED: S4-FIX`) | `excludeFromSemantics: true` on the region's detector (one line) |
| `lib/wiring/files_home_wiring.dart` (`EXTENDED: S4-FIX`) | `_rowActions` passes `mediaOf` (one line) |
| `packages/danaview_documents/test/pdf/viewer/pdf_viewer_top_bar_test.dart`, `test/pdf/compress/pdf_compress_threshold_test.dart`, `test/v12/s4_fix/s4_fix_selection_test.dart` (new, `OWNER: S4-FIX`) | the fixes' tests (below) |
| `packages/danaview_documents/test/pdf/{viewer/pdf_viewer_test,annotate/pdf_annotate_viewer_test,sign/pdf_sign_viewer_test}.dart`, `test/v12/s3_qa/s3_matrix_test.dart`, `test/v12/s4_qa/s4_matrix_test.dart`, `integration_test/v12/s4/s4_pdf_tools_test.dart` (`EXTENDED: S4-FIX`) | reach a moved action through View options; the S4 matrix checks the top bar strictly (`S4Q_STRICT_TOP_BAR` is gone) and scrolls a long menu to its item; the E2E as above |

**Tests (S4-FIX)**

- `pdf_viewer_top_bar_test.dart` (74): every S4 tool reported, a table of contents and the app's file
  menu, at 280, 320, 360, 375, 390, 402, 414, 440, 568, 768, 1024, 1280 pt × text scale 0.85, 1.0,
  1.35: no overflow; View options and the file menu on screen; the name ≥ 64 pt; the bar shows the
  actions in order and View options lists exactly the rest; everything in the bar from 768 pt, Search,
  Pages and Contents in it from 375 pt; 44 pt labelled targets in the bar and the menu. Annotate and
  Sign mode bars at 280–1280 × 0.85–1.35 without the file menu (it comes back on leaving). At 280 pt
  Contents, Annotate, Sign… and Organise pages work from the menu.
- `s4_fix_selection_test.dart` (7, the app composition over an in-process library, 390 and 1280 px): a
  long press selects a PDF in Documents and nothing opens; a tap toggles a PDF and a Word file while
  selecting; a selected row says "selected 1"; a long press on a selected row deselects; a long press
  dragged over three rows selects the range in drag order; the selection continues on the All page and
  "Merge into PDF" receives the two PDFs and the photo in pick order; a Word file in the selection
  hides it; a long press on an All page card starts the selection. With the wiring line removed, all 7
  fail.
- `pdf_compress_threshold_test.dart` (5): the rule's edges (S4-Q's 14 B, exactly 4 KB, exactly 5 %, a byte
  under) and the controller: 14 B of 11 KB, 3 % of 300 KB and 3.5 KB of 20 KB end "not smaller" with
  nothing saved and no temporary file; 50 % saves "Notes (compressed).pdf".


Also run green (plain, `-j 1`): `danaview_documents` `test/pdf` (**246**, incl. the viewer, annotate, sign,
merge and compress tests), `test/v12/s4_qa/s4_matrix_test.dart` (**11**, strict top bar, no "known
defect" line) and `test/v12/s3_qa/s3_matrix_test.dart` (**11**), `test/v12/filters` + `test/v12/selection`
(**57**), `test/v12/wiring/{s3_wiring,s4_wiring,s4_pdf_tools_wiring,s4_compress_wiring,s4_annotate_wiring,s4_sign_wiring}_test.dart`
(**51**), `test/architecture/dependency_rules_test.dart`, `scripts/ci/v12/home_preservation.sh -j 1`
(**403**); `flutter analyze --fatal-infos` clean for `danaview_documents`, `danaview_features`,
`lib/wiring`, the touched test directories and `integration_test/v12/s4`. Not run (lean QA; device only):
the S4 E2E on the iPhone 17 Pro with the updated step 5 and tool access (`run_s4_e2e_ios.sh`), for S4-R's
pass. Deferred: no device available.

### 10. Re-check after S4-FIX (S4-Q2)

Ticket **S4-Q2**, Mac half, on `v1.2-wip`, 2026-11-22, 22:35–23:00. Lean QA: only what failed or changed
in S4-FIX is re-run (the S4 E2E on the device, the top bar at 375 / 402 pt on a PDF with a table of
contents, the long-press selection of a PDF in the All and Documents tabs through Merge into PDF); no
other suite. Simulator: the owner's booted **iPhone 17 Pro** (iOS 26.5, `03808BF6`, 402 pt) only, through
`run_s4_e2e_ios.sh` (installed app, data, App Group container and preferences copied aside and put back;
nothing booted, shut down or erased). No product code changed, no flag flipped, version `1.0.0+1`,
nothing downloaded.

**Gate verdict (Mac half): green.** FIX-S4Q-1 and FIX-S4Q-2 hold on the device; every other E2E step
passes as in §2; the second reader passes every result. Android Emulator half: pending Windows (§7),
does not block the iOS gate. Next: S4-R.

**What changed in the QA harness** (no product code):

- `make_s4_docs.swift` / `.sh` (`EXTENDED: S4-Q2`): the report now has a **table of contents** (6
  outline entries through `CGPDFContextSetOutline`; PDFKit's `outlineRoot` + `write` drops the outline on
  this macOS), so the viewer shows Contents, the case FIX-S4Q-1 failed on. Text, pages and picture are as
  before (all 6 tokens in `pdftotext`).
- `s4_pdf_tools_test.dart` (`EXTENDED: S4-Q2`): step 2 checks the top bar on the report at the device's
  width and at **375 pt** (the view emulated narrower, `tester.view.physicalSize`, then reset): no
  exception, every bar button fully on screen and 44 pt, View options and the file menu in the bar, each
  of the six tools in the bar or View options exactly once. Step 5 adds the **All page** (the Home's
  search, empty query): a long press on the report's card, a tap on the form's card, Merge into PDF.
  `viewerMenu` scrolls View options to its item (S4-Q2-1 below).
- `run_s4_e2e_ios.sh` (`EXTENDED: S4-Q2`): the restore check leaves out `Library/SplashBoard` (launch
  snapshots iOS writes on install / launch). The first run's check flagged only those four `.ktx`
  snapshots; the binary, the data and the App Group container were identical (checked by hand), so the
  copy was then removed.

**Results**

| Check | Where | Result |
|---|---|---|
| S4 E2E, flag on (`run_s4_e2e_ios.sh`) | iPhone 17 Pro | **1 test, pass** (4 min 6 s in all, Xcode build 23 s); restore: binary and data match the copies. A first run failed at step 6 only because the E2E's `viewerMenu` did not scroll the menu (S4-Q2-1); fixed in the test, re-run green |
| Top bar, report with a table of contents, 402 pt (device) | iPhone 17 Pro | **pass**: bar Back, Search, Pages, Contents, Organise pages, View options, File actions; View options adds Annotate, Sign…; no overflow, all on screen |
| Top bar, same, 375 pt (emulated on the device) | iPhone 17 Pro | **pass**: bar Back, Search, Pages, Contents, View options, File actions; View options adds Organise pages, Annotate, Sign…; no overflow |
| Top bar 280–1280 pt × 0.85–1.35 (incl. 375, 390, 402) with a table of contents | `danaview_documents` `test/pdf/viewer/pdf_viewer_top_bar_test.dart` | **74 pass** |
| Documents tab: long press on the form's row → selection; two photos added in Photos; Merge into PDF | iPhone 17 Pro (E2E step 5) | **pass**: the selection starts from the PDF row (no Add files fallback), 4 pages, text kept, 1 393 ms |
| All page: long press on the report's card → selection (nothing opens); tap the form's card; Merge into PDF | iPhone 17 Pro (E2E step 5) | **pass**: 8 pages in pick order (report, then form), all tokens, 737 ms |
| Selection in Documents / All, Merge into PDF (composition test) | `test/v12/s4_fix/s4_fix_selection_test.dart` | **7 pass** (plain and with the flag) |
| S4 overflow / accessibility matrix (strict top bar) | `test/v12/s4_qa/s4_matrix_test.dart` | **11 pass** (plain and with the flag) |
| Second reader (poppler) | `check_s4_outputs.py build/e2e/s4_out/03808BF6-… build/e2e/s4_docs` | **ALL PASS (12 files)**, incl. the new `merge_all_page` (8 pages, 8/8 tokens) |
| Analyze | `flutter analyze --fatal-infos integration_test/v12/s4 test/v12/s4_qa test/v12/s4_fix` | clean |

Other E2E numbers, unchanged in kind from §2: organise 1 534 ms; 200-page organise 4 993 ms; Replace and
the outside-file rule; Merge with… 10 pages; compress scan High "not smaller" (FIX-S4Q-3, documented),
Medium 837 403 B, Small 379 180 B; the report (now with its outline, 2 231 579 B) Medium 154 604 B; the
200-page file, the partner and the small text PDF "not smaller", no file (FIX-S4Q-4's threshold); annotate,
sign (3 stamps burned in), password outputs encrypted, saved signatures backup-excluded and deleted from
Settings › Privacy, originals unchanged, staging empty, no `HttpClient`.

**Defects and observations (S4-Q2)**

| # | Item | Owner | Status |
|---|---|---|---|
| S4-Q2-1 | View options is capped at 420 pt and scrolls. On the iPhone 17 Pro with a table of contents, Annotate and Sign… move into it (FIX-S4Q-1), so Compress… and Open in another app start below the fold: the user scrolls the menu to reach them. Works; could be tidier (e.g. a taller cap on tall phones, or the tools grouped) | UX / HOM-24 viewer | open, low (does not block) |
| FIX-S4Q-1, FIX-S4Q-2 | As §8 | S4-FIX | verified on the device |
| FIX-S4Q-3 | As §8 | HOM-31 | documented behaviour (seen again: High on the scan "not smaller") |

Not done (lean QA): the flag-off E2E run, the iPad, VoiceOver, manual finger checks, the native XCTests
(no native code changed since S4-W). Device-only checks (real iPhone): deferred: no device available.

Evidence (not committed): `build/e2e/s4_out/03808BF6-4E05-4FAD-8A27-94DE9CBA99E2/` (12 result PDFs,
`manifest.json`) and `….log`.


## Release candidate

Ticket **S4-R2** (Mac half; the first S4-R stopped because S4-Q was red), on `v1.2-wip`,
2026-11-22, 23:15–23:40. **Gate check:** S4-Q2 (§10) is green on the Mac half, so the candidate was
built. Nothing was signed, uploaded or changed in the signing settings; no flag was flipped in code;
the version files were not touched (`pubspec.yaml` `1.0.0+1`, `app_info.dart` `1.0.0`); nothing was
downloaded. This report is the only file S4-R2 changed.

**Tree.** The release archive was built on `abe9760c` plus the uncommitted S5 editor work of the
builders working in the same checkout (18 files of `danaview_editor/lib`, `danaview_editor_fonts/FONTS.md`;
the backup job committed them as `f8c5e4af` at 23:24, and `karaoke_section.dart` changed while the
archive built). The smoke build is `f8c5e4af` (library code clean, only S5 tests uncommitted). See
N-S4R-1: the S5 code is in the candidate by design.

### iOS release build

```text
LANG=en_US.UTF-8 flutter build ipa --release --no-codesign --build-name=1.0.0 --build-number=1 \
  --dart-define=DANAVIEW_EDITOR=true --dart-define=DANAVIEW_AUTO_CAPTIONS=true \
  --dart-define=DANAVIEW_FILES_HOME=true --dart-define=DANAVIEW_PHOTO_EDITOR=false \
  --dart-define=DANAVIEW_BEAUTY=false --dart-define=DANAVIEW_AI_STUDIO=false
```

The S3-R flag set (S4 adds no flag). `DANAVIEW_AI_STUDIO=false` is the S5/S6 flag that must stay off;
rich subtitles, fonts and presets ship unflagged under `DANAVIEW_EDITOR` (ARCH v1.2 V2-04, V2-221).
`WhisperCore.xcframework --status` reports **stale** only because its stamp records Xcode 26.6 and the
machine now has Xcode 27.2 (with the stamp's Xcode the status is up-to-date: same whisper commit,
vendored tree and script); used as is, nothing rebuilt or downloaded (N-S4R-2).

| Check | Result |
|---|---|
| Build | **pass**, Xcode archive 202.6 s (225 s in all): `build/ios/archive/Runner.xcarchive` (257.1 MB with dSYMs; S3 264.0 MB); `--no-codesign` skips the IPA export. Flutter's only warning: the default launch image (owner asset, as S1–S3) |
| Info.plist (archived `Runner.app`) | `1.0.0` / `1`, `MinimumOSVersion 15.0`, `com.vecvel.danaview`; `NSPhotoLibraryUsageDescription`, `NSPhotoLibraryAddUsageDescription` the S2 texts; `LSSupportsOpeningDocumentsInPlace true`, `UIFileSharingEnabled true` |
| Document types (flag on) | all five as S3: Video Media **Owner**; Image, PDF Document, Office Document, Text Document **Alternate** |
| Share Extension | `PlugIns/DanaviewShare.appex` (172 KB): `com.vecvel.danaview.share`, `1.0.0` / `1`, min 15.0, `com.apple.share-services` |
| **`danaview_pdf_privacy` bundle (D-S4W-2)** | **present**: `Frameworks/danaview_pdf.framework/danaview_pdf_privacy.bundle/PrivacyInfo.xcprivacy` — FileTimestamp `C617.1`, DiskSpace `E174.1`, no tracking, no collected data. The binary's required-reason symbols (`volumeAvailableCapacity`, `NSURLVolumeAvailableCapacityKey`) are covered |
| Privacy manifests | app and `DanaviewShare.appex` (FileTimestamp `C617.1`, DiskSpace `E174.1`), `danaview_pdf`, `danaview_library_native`, `danaview_editor_engine`, `danaview_whisper`, Flutter, file_selector, shared_preferences, wakelock_plus, package_info_plus. `objective_c.framework` ships none and imports no required-reason API (`nm -um`) |
| `check_ios_min_os.sh --min 15.0` on the archived `Runner.app` | **OK**: 30 binaries (S3 30), 1608 strongly bound symbols probed (S3 1524), weak allowlist BackgroundTasks. New in the weak-linked list: `_Translation_SwiftUI`, from Flutter 3.50's `Flutter.framework` (weak, allowed) |
| `nm -um` `NEWLAPACK` on `Runner`, `Frameworks/*` and the appex | none |
| App Group entitlement | not in the unsigned bundle (`--no-codesign`); unchanged sources since S3 (`group.com.vecvel.danaview` in both targets). Confirm on the owner's signed archive (checklist item 6) |

**Size** (unsigned, archive's `Runner.app`, same method as S2/S3):

| Measure | S3 candidate | S4 candidate | Delta |
|---|---|---|---|
| `Runner.app` on disk | 66.1 MB (67 736 KB) | **71.4 MB (73 156 KB)** | +5.3 MB (+8.0 %) |
| `Payload/Runner.app` zipped (`zip -9`) | 26.1 MB (26 066 864 B) | **28.3 MB (28 323 978 B)** | +2.26 MB (+8.7 %) |
| Parts | App 23.3 MB, `danaview_pdf` 732 KB, appex 172 KB | App 28.7 MB (Dart 16.8 MB, assets 11.8 MB), `danaview_pdf` 1 200 KB, appex 172 KB | App +5.4 MB, of which **2.7 MB are S5's bundled Noto script fonts** (AIS-22, `danaview_editor_fonts/noto`, 13 families) and the rest S4 + S5 Dart; `danaview_pdf` +468 KB (the S4 native tools); other frameworks slightly smaller (Flutter 3.50) |

Without the S5 fonts the S4 growth would be about +2.6 MB on disk; the S4 tools themselves cost about
0.5 MB native plus their Dart.

### Install and smoke on the iOS Simulator (iPhone 17 Pro, iOS 26.5)

Debug simulator build of the same defines (`flutter build ios --simulator --debug`, 127 s; release
can't run on a simulator), installed **over** the owner's Danaview on the owner's booted iPhone 17 Pro
(`03808BF6`) with the `run_s4_e2e_ios.sh` procedure by hand: the installed `Runner.app`, its data
container (522 MB) and its App Group container copied aside first; afterwards the copy reinstalled and
the data, App Group and preferences put back (`rsync --delete`, `defaults import`). **Restore check:
binary, data (without `SplashBoard`) and App Group identical to the copies**; the copies were then
deleted. No simulator booted, shut down or erased; the iPad was not touched. The smoke ran on the
owner's library (photos, one project) plus `s4_report.pdf` (6 pages with a table of contents) and
`s4_scan.pdf` from `build/e2e/s4_docs/` (local, `make_s4_docs.sh`), placed in the app's Documents
folder only (wiped by the restore). Driven by hand, every system sheet real:

| Step | Result |
|---|---|
| Launch | pass: the owner's Home (Home, Videos, Photos, Documents tabs; Library, Editor, More bar); no prompt, no error |
| Import › From Files (system picker, On My iPhone › Danaview, multi-select 2 PDFs) | pass: both "Imported" in the sheet's list |
| Documents tab | pass: `s4_report.pdf 2.1 MB · 22 Nov 2026 · 6 pages`, `s4_scan.pdf … · 4 pages` with page thumbnails (the S3-R note N-S3R-1, no page count, is closed) |
| Open the report | pass: PDFKit viewer "Page 1 of 6"; top bar at 402 pt **Back, name, Search, Pages, Contents, Organise pages, View options, File actions**, no overflow (FIX-S4Q-1 holds in the release defines); View options lists Annotate, Sign…, Merge with…, Copy selected text, Fit width, Layout, and after a scroll Compress…, Open in another app (S4-Q2-1, low) |
| Compress… › Medium | pass: estimate "about 142 KB"; "Saved as "s4_report (compressed).pdf"", 2.23 MB → 155 KB, 93 % smaller (the E2E's 154 604 B); the new row appears first in Documents, 6 pages, original unchanged (see N-S4R-3 for the units) |
| Organise pages (top bar) | pass: "s4_report.pdf · 6 pages", 2-up page grid, bottom bar Select all, Rotate, Delete, Extract, Split; Save disabled until a change; Back leaves without a file |
| Editor tab | pass: the hub (Video: New project and the owner's project; Photo: Rotate photo, Photos to PDF; Document: Merge PDFs, Organise pages); no AI Studio entry seen (`DANAVIEW_AI_STUDIO=false`) |
| Rule 30 | pass: of the session's 1 177 `Runner` log lines, the 6 naming a test file are iOS's own (DocumentManager, file coordination); none from Flutter or the app. The Flutter lines are only engine frame-time notices |

Not repeated (lean QA; S4-Q2 ran them on this device two hours earlier): Annotate, Sign, Merge, password
PDFs, saved signatures, the All-page selection, the second reader. Not done: the flag-off build, the
Share Extension (unchanged since S3-R), VoiceOver. Device smoke of a signed build (iPhone 12, iPhone 7
iOS 15.8, iPhone 8 iOS 16.7): deferred: no device available.

### Android candidate

Windows / Android lane: **pending** (owner priority 2026-11-22: iOS first; does not block the iOS
candidate). On Android today the S4 surfaces are HOM-28A / HOM-31A (organise, merge, compress);
Annotate and Sign wait for HOM-29A / HOM-30A (D-S4W-4).

### Release checklist (S4)

| # | Item | Owner | Status |
|---|---|---|---|
| 1 | Gate: S4-Q Mac half green; Android half | S4-FIX / S4-Q2; Windows | **Mac green** (S4-Q2, §10); Android half pending Windows (§7), does not block iOS |
| 2 | Version `1.0.0+1` (never bumped) | S4-R | **done** (in the tree) |
| 3 | iOS release build with the S1–S4 flag set (AI Studio off), Info.plist, document types, appex, `danaview_pdf_privacy` inside `Runner.app`, min-OS, `NEWLAPACK`, privacy manifests, size | S4-R | **done** (above) |
| 4 | Simulator install and smoke, owner app data kept | S4-R | **done** (debug build, iPhone 17 Pro, restore verified) |
| 5 | Which tree to sign: this candidate carries unfinished S5 editor work (N-S4R-1). Sign either the S5-gated tree once S5-Q is green, or rebuild this command on the commit the lead names as the S4 gate | **owner** / lead | open |
| 6 | Signing: two App IDs with the App Group `group.com.vecvel.danaview` (`ios/fastlane/SHARE_EXTENSION.md`), S1 §Signing commands with `DANAVIEW_FILES_HOME=true`; check both signed entitlements; fastlane still blocked by FIX-S1R-1 (no dart-defines in the lanes) | **owner** | open |
| 7 | Rebuild `WhisperCore.xcframework` under Xcode 27.2 before the signed build (`build_ios_xcframework.sh --if-missing`; N-S4R-2) | **owner** / ENG | open, low |
| 8 | Device smoke incl. the PDF tools on iOS 15–17 and the Share Extension under its memory limit | owner / lab | deferred: no device available |
| 9 | Upload (internal until the owner's go); privacy report from the signed archive (app, extension and the new `danaview_pdf` manifest: FileTimestamp, DiskSpace; no data collected) | **owner** | open |
| 10 | `legalEffectiveDate` (still `11 October 2026`); the owner's review of the S4 privacy and terms wording (§Wiring); the hosted privacy page regenerated from a flag-on build | **owner** | open |
| 11 | Store answers: App Privacy unchanged ("Data Not Collected"); add the App Review note for the PDF tools (§Wiring "Store-answer deltas"); confirm export compliance (encrypted PDF results use PDFKit's standard PDF security with the user's own password, no cryptography of Danaview's own) | **owner** | open |
| 12 | Android release build and emulator smoke | Windows lane | pending |
| 13 | `macos/Podfile.lock` checksums (D-S4W-6) at the next macOS `pod install` | macOS build owner | open, low |

### Notes (S4-R2)

- **N-S4R-1** (owner decision, not a defect): by ARCH v1.2 V2-04 / V2-221 rich subtitles, fonts and
  presets are not flagged, so this candidate's editor contains the S5 work in progress (rich cue
  editing, karaoke, timing tools, emoji flows, the 13 bundled Noto families, 2.7 MB) even with every S5
  flag off. Nothing of it was smoked here. The S4 PDF tools themselves are unaffected (`danaview_pdf`,
  `danaview_documents`, the S4 wiring did not change since S4-Q2). Checklist item 5.
- **N-S4R-2** (low, ENG): `WhisperCore.stamp` records Xcode 26.6; the machine is on Xcode 27.2, so
  `--status` says stale although the sources and script are unchanged. The candidate links the 26.6
  build (min-OS check OK). Rebuild before signing so the stamp and the toolchain match.
- **N-S4R-3** (low, HOM-31 / HOM-18): file sizes use two unit systems. The Compress sheet shows
  decimal units ("2.23 MB → 155 KB" for 2 231 579 → 154 604 B), the library rows binary ones ("2.1 MB",
  "151 KB" for the same files), so the saved file looks 4 KB smaller in the list than the sheet said.
  Pick one formatter for both.
- S4-Q2-1 (View options needs a scroll to reach Compress… on the iPhone 17 Pro) seen again; low, open.

**S4-R2 Mac verdict: green as a build and packaging candidate.** The iOS candidate (`1.0.0+1`, S1–S4
flags, AI Studio off) builds in release with all five document types, the embedded Share Extension and
the new `danaview_pdf_privacy` bundle, passes the 15.0 min-OS and `NEWLAPACK` checks, grows 5.3 MB on
disk / 2.26 MB zipped over S3 (2.7 MB of it S5's Noto fonts), and smokes green on the owner's iPhone 17
Pro simulator (import, Documents with page counts, viewer top bar, Compress, Organise pages, Editor hub,
rule 30) with the owner's app and data restored exactly. Not signed or uploaded. Open for the owner:
which tree to sign (N-S4R-1), signing with the App Group, the Whisper rebuild, the legal date and
wording, the store answers and upload; Android is the Windows lane.
