# Danaview 1.2.0 build state

Delivery by release slice (BUILD_PLAN §1A). Branch `v1.2-wip`; Android lane `origin/v1.2-android`.
Last update: 2026-11-23 (S4 and S5 Mac halves done; S6 + S8 iOS started).

| Slice | State | Notes |
|---|---|---|
| **S1** Foundations + speed test | **Done on both platforms** (owner items open) | Mac: AIS-01, INT-101, HOM-01, HOM-16, ST-01…ST-05, S1-W, S1-Q Mac half, S1-R iOS candidate. **Android (Windows, 968a10e):** S1-Q Android half green (v1.1 suite 17/18 + 4/4 extras with every 1.2 flag off; s13 only on emulator mic silence, accepted), S1-R Android candidate 1.0.0 (1) AAB 95.4 MB passes check_native_libs.sh, release APK smoke green. Device observations to confirm: OBS-S1A-1 (release player barely advanced the 1080p fixture on the emulator), OBS-S1A-2 (VIEW intent to the running app stays on Home). Windows-host test portability FIX-S1Q-A1…A5 being fixed on the Mac. Owner items: legal date, Q-S1 wording, M-Lab store answers, signing, upload (at the 1.0.0 release). Report: `qa/S1-QA.md` |
| **S2** Photos & Files Home | **Done on both platforms** (owner items open) | Mac half as before (S2-Q green, S2-R iOS candidate, FIX-S2R-1, D-7). **Android (Windows, `f125f8c`):** D-3, HOM-02A, HOM-04A, HOM-20A, HOM-22A; D-7 verified; S2-Q Android half green (S2 E2E on API 35, full v1.1 suite with the flag 17/18 + 7/7, bmgr backup checks); S2-R Android AAB 101.0 MB (+5.5 MB), native-lib checks pass, release smoke green. Open, low: FIX-S2Q-A1 (E2E expects the platform's primary save target), FIX-S2Q-A2 (e2e_android.sh define pass-through), OBS-S2A-1 (picker names), OBS-S2A-3 (video-only album chips). Report: `qa/S2-QA.md` |
| **S3** Documents: view and share-in | **Done on both platforms** (2026-10-23) | Mac half as recorded (S3-Q green, iOS RC 26.06 MB). **Android (Windows, 90c7a5b7):** HOM-25, HOM-21A (flag-gated alias); S3-Q Android green (S3 E2E with real intents, v1.1 suite with the flag, flag-off check, tablet grids); S3-R Android AAB 108.2 MB (+7.2 MB), native-lib checks pass. FIX-S3Q-A1 (Office MIME by extension) and A2 (PdfBox-Android + Bouncy Castle licences) fixed. Low items carried to S4. Report: `qa/S3-QA.md` |
| **S4** Documents: PDF tools | **Mac half done** (2026-11-22) | HOM-28…31, S4-W, S4-Q (re-check green after S4-FIX: viewer top bar overflow, PDF long-press selection, compress copy threshold), S4-R iOS candidate 1.0.0 (1), 71.4 MB on disk / 28.3 MB zipped. **Android (Windows):** HOM-29A, HOM-30A, S4-Q/S4-R Android halves. Owner items: legal date, store wording, export compliance, signing. Report: `qa/S4-QA.md` |
| **S5** Rich subtitles | **Mac half done** (2026-11-23) | AIS-02…07, AIS-12…26 (AIS-27 not scheduled), S5-W, S5-Q green (S5 E2E on the iPhone 17 Pro), S5-R iOS candidate 73.4 MB on disk / 28.4 MB zipped; review findings fixed after the gate (AIS-05/12/14/19/21/22/25). **Android (Windows), blocking the Android build:** AIS-24 MediaPicker.kt must handle `MediaPickKindMsg.FONT`; also the AIS-14 Kotlin karaoke decoder (contract `karaoke_cue.json`), the AIS-22 AAB size delta, S5-Q/S5-R Android halves. Open low: FIX-S5Q-2, O-S5Q-1/2, O-S5R-1, D-S5W-5…8. Report: `qa/S5-QA.md` |
| **S6** AI Studio + speakers, **S8** Still Photo Mode | **Mac halves in progress** (owner 2026-11-23: iOS only for now) | AIS-44 decisions: stock sherpa_onnx (+26 MB iOS), TitaNet-small, models from the owner's own HF repo |
| S7, S9 | Not started | |

## S4: S4-W wiring and legal (Mac lane, 2026-10-30, branch `s4-w`)

**Done.** Report: `qa/S4-QA.md` §Wiring. No feature work; flag defaults unchanged.
- **Wiring audit** from the app root (`filesHomeOverrides` → `documentsOverrides` →
  `pdfToolsOverrides`): the viewer's Organise pages / Annotate / Sign / Merge with… / Compress…,
  the file menu's Organise pages / Merge with… / Compress… / Sign…, the multi-select Merge into PDF
  and Settings › Privacy's saved signatures each appear only where `danaview_pdf` reports the tool
  (iOS and macOS: all; Android now: page tools + compress; Android + HOM-29A/30A: all; Windows and
  Linux: none) and never with the flag off. **Fixed:** the selection bar never offered Merge into
  PDF (`fileSelectionGroupMerging` once the merge handler is wired). New root test
  `test/v12/wiring/s4_wiring_test.dart` (flag off + six capability sets).
- **Legal:** S4 privacy and terms blocks (`pdfToolsStoredBullets`, `pdfToolsPermissionBullets`,
  `pdfToolsChoiceBullets`, terms "PDF tools and signatures"), only with the flag; PdfBox-Android's
  licence entry carries Apache PDFBox's NOTICE and names the tools; signature fonts already listed
  (bundled OFL content fonts). Android backup rules exclude `files/signatures` (Auto Backup, cloud,
  device transfer; done here for HOM-30A). Store answers: no new data type. **Fixed:**
  `danaview_pdf` now bundles a `PrivacyInfo.xcprivacy` (file timestamp C617.1, disk space E174.1).
  Test `test/v12/legal/s4_pdf_tools_text_test.dart`.
- **iOS fix (Windows lane report):** the PDF tools created outputs non-exclusively and their
  cleanup deleted the output path even when another writer's file appeared there after the early
  check. `Classes/Tools/PdfNewFiles.swift` claims each output with `O_CREAT | O_EXCL` and the
  cleanup deletes only claimed files (page tools, annotate, sign, compress), as Android does.
  XCTests `Tests/Tools/Core/PdfOutputOwnershipTests.swift` (6) and a compress race test; they fail
  against the old cores.
- **Results:** XCTests `run_xctests.sh macos` green (79 incl. the 6 new), `ios-typecheck` green,
  `ios-sim` on iPhone 17 (iOS 26.5) green (58 incl. the 6 new); `run_compress_xctests.sh` macOS and iPhone 17 green (10 incl. the new one). Dart: wiring,
  legal, architecture, file actions, selection, library storage plain and with the flag;
  `home_preservation.sh` green; `flutter analyze --fatal-infos` on the touched paths clean.
- **For Windows:** HOM-30A must not add the `signatures` backup rule again (done); report
  `annotate` / `sign` in `PdfAnnotator.supported` / `PdfSigner.supported` only when they work: the
  Android wiring for them is already tested with that capability set.

## S4: HOM-31 compress (Mac half, 2026-10-30, branch `s4-hom31`)

**Built.** A compress sheet (`danaview_documents/lib/src/pdf/compress/`): the size now, High quality /
Medium / Small with each preset's estimated ("about 3.1 MB") or measured size, one Compress button,
a cancelable progress bar, then "Saved as “<name> (compressed).pdf”" with before → after and the
saving, or "This PDF is already as small as <preset> can make it. Nothing was saved." (no file is
kept). The result is imported as a NEW library file next to the original (the original's folder;
`Imported` for a linked-folder PDF; a clash gets " (2)"); the original is never modified (G-H6).
Entry points, behind `DANAVIEW_FILES_HOME` (defaults unchanged): "Compress…" in the PDF viewer's
top-bar menu (with the password the file was unlocked with) and HOM-22's file menu of a PDF
(`FileAction.compressPdf`, `compressPdfHandlerProvider`), shown only when the plugin lists
`PdfTool.compress`.

**Apple engine (`danaview_pdf/darwin/Classes/Compress/`).** Stage 1: PDFKit
`write(to:withOptions:)` with `saveImagesAsJPEGOption`, plus `optimizeImagesForScreenOption` (about
144 dpi) for Medium and Small, on iOS 16.4+ / macOS 13.4+ (the options' real availability; the plan
said 16 / 13). Stage 2 (`PdfImageRewriter`): PDFKit has no JPEG quality and a single resolution
step, so High collapsed into "no change" for PDFs of camera JPEGs (measured: 4,852,207 → 4,852,330
B); the image XObjects of stage 1's file (Quartz writes a classic xref table) are re-encoded at the
preset's quality and scale (High q0.75 ×1, Medium q0.6 ×1 after the screen step, Small q0.45 ×0.67
after it; below 16.4 / 13.4 stage 2 alone with ×0.75 / ×0.5), every other object copied byte for
byte, an image replaced only when that saves ≥ 10 %. CMYK, indexed, masked, decode-array and
soft-mask images are left alone; JPX / JBIG2 / CCITT pass through. Encrypted files are compressed
from an unencrypted page copy (PDFKit writes an unlocked document back encrypted, which stage 2
can't read) and written back encrypted with the same password. Off the main thread, cancel polled
before each stage, per image and before the write; only `outPath` is written, once, at the end.

**[VERIFY: HOM-31] closed: PDFKit's options alone do not hit the targets** (no quality control,
High = no change on JPEG PDFs); with the stage-2 image re-encoder they do. Measured (XCTests,
generated fixtures, `run_compress_xctests.sh`; iPhone 17 Pro simulator, iOS 26.5, and macOS 26):

| Fixture (3 pages) | Before | High | Medium | Small | Text |
|---|---|---|---|---|---|
| Scanner style: 300 dpi Flate bitmaps + a text line | 28,196,240 B | 4,042,875 (−85.7 %) | 181,269 (−99.4 %) | 67,738 (−99.8 %) | token found on every page |
| Camera style: the same as q0.92 JPEGs | 4,847,623 B | 3,972,453 (−18.1 %) | 187,741 (−96.1 %) | 68,003 (−98.6 %) | token found on every page |
| Text only (40 lines a page, no images) | 13,708 B | 13,870 | 13,870 | 13,870 | selectable (`PDFPage.selection(for:)`) and searchable (`findString`) with every preset; +162 B, so the sheet says "not smaller" and saves nothing |

(macOS: scan 28,200,824 → 4,039,991 / 191,470 / 72,215; camera 4,852,207 → 3,942,754 / 201,254 /
72,745; text 20,642 → 20,793.) Rendered pages differ from the source by a mean 0.1–0.6 / 255.
Stage 2 alone (the < 16.4 path) on Quartz Flate images: 5,377,298 → 106,716 B (Medium fallback).
Estimates: exact for ≤ 4 pages; a 9-page file sampled from 4 pages estimated Medium at 508,728 B
vs 501,594 B written.

**API surface.** Pigeon: an additive block `PdfCompressEstimateMsg` + `PdfCompressHostApi.estimate
(PdfToolInputMsg)` at the end of `pigeons/pdf_api.dart` (generated Dart / Swift / Kotlin regenerated,
additions only); the job itself is the frozen `PdfToolsHostApi.compress` / `cancel` with
`toolProgress` events (`PdfJob.progress(fraction:pagesDone:pagesTotal:)` added for non-page
progress). Dart (`danaview_pdf`): `PdfCompressPreset`, `PdfCompressEstimate`, `PdfCompressOutput`,
`PdfCompressEngine` (estimate / compress(jobId, path, preset, outPath, password, onProgress) /
cancel), `PlatformPdfCompressEngine`. `danaview_documents`: `showPdfCompressSheet`,
`PdfCompressPanel`, `PdfCompressController`, `PdfCompressSave`, `compressedPdfName`,
`PdfViewer.onCompress` / `pdfViewerBuilder(onCompress:)` (`PdfCompressLauncher`). App wiring
(`lib/wiring/documents_wiring.dart`): `pdfCapabilitiesProvider`, `pdfCompressEngineProvider`,
`saveCompressedPdf` (ImportService, staged copy, keep-both), `pdfCompressLauncher`,
`compressPdfHandler`.

**Tests.** XCTests: `Tests/Compress/run_compress_xctests.sh macos | ios "<simulator>"` (9 core
tests: shrink per preset and High > Medium > Small, same picture, text selectable and searchable,
stage 2 alone on Flate, encrypted stays encrypted, estimates, cancel at every poll leaves no file
and no temp directory, typed errors) and 3 glue tests in `Tests/Compress/Glue/` run by
`Tests/Viewer/run_xctests.sh macos` (tool listed, compress over Pigeon, cancel → `cancelled` and no
file, estimate API). Dart: `danaview_pdf/test/compress` (wrapper), `danaview_documents/test/pdf/
compress` (idle, running, cancel, done, not smaller, error with a fake engine; closing mid-run
cancels; the viewer's menu entry; overflow + 44 pt + labels at 280 / 375 / 1280 × 0.85 / 1.35 in
every state), `test/v12/wiring/s4_compress_wiring_test.dart` (flag off/on, platforms, file menu,
a real library save next to the original). HOM-24's surface test now lists `PdfCompressHostApi`
and no longer treats Compress/ as a placeholder; the architecture test allow-lists the one XCTest
measurement print (`hom31MeasurementLine`, counts only).

**Android contract for Windows' HOM-31A** (PdfBox-Android 2.0.27.0 per HOM-27):
- Implement `PdfToolsHostApi.compress` in `android/.../pdf/compress/` (rule 27's tool directory):
  open the input read-only (password from `PdfToolInputMsg.password`), write only `outPath`, which
  must not exist (`invalidArgument`), once at the end; on cancel (`cancel(jobId)`, polled per image)
  or failure delete it and answer `cancelled` / a typed code; reply `PdfToolResultMsg(outPaths:
  [outPath], pageCounts: [n], sizesBytes: [size])`; emit `toolProgress` with `fraction` 0…1.
- Re-encode image XObjects only (`PDImageXObject` → opaque copy `setHasAlpha(false)` →
  `JPEGFactory`, as HOM-27 found); keep text, fonts and vectors; skip CMYK / indexed / masks /
  1-bit; replace an image only when it saves ≥ 10 %. Presets as the Apple engine's intent (High
  full resolution at high quality, Medium ~144 dpi, Small lower again; HOM-27 measured q0.85/100 %,
  q0.6/75 %, q0.4/50 %; Apple's ImageIO quality scale differs from Java's, so tune by result: outputs
  must shrink High > Medium > Small on an image-heavy file). An encrypted input stays encrypted
  with its password.
- Report `PdfToolKindMsg.compress` in `capabilities().tools`: the viewer's "Compress…" and the file
  menu action appear only then (the app wiring already handles Android).
- Optional: `PdfCompressHostApi.estimate` (register `PdfCompressHostApi.setUp`). Unregistered, the
  Dart side gets `channel-error`, shows no estimates and sizes appear after a run. If implemented:
  exact for ≤ 4 pages, else from 4 evenly spread pages scaled by the file size.
- Never return a larger file as an error: the sheet compares sizes and says "not smaller".

**Open.** Real-world PDFs (Office exports, phone scans) still to be measured on a device in S4-Q
(only generated fixtures here, no downloads). iOS 15.x–16.3 devices take the stage-2-only path
(covered by `testRewriterAloneRecompressesQuartzFlateImages`, not run on an iOS 15 simulator).
Very large files are processed in memory (stage 1's file is read into memory and the output is
built there). The compressed copy's source label in File info is "Files" (no PDF-tool source hint in
the library schema).

## S4: HOM-28 page tools (Mac half, 2026-10-30, branch `s4-hom28`)

**Built.** Behind `DANAVIEW_FILES_HOME` (`lib/wiring/pdf_tools_wiring.dart`; nothing with the flag off).
- **Native (iOS/macOS, PDFKit):** `darwin/Classes/Tools/PdfPageToolsCore.swift` (Flutter-free) and
  `PdfPageTools.swift`: merge (PDFs, and images as pages: orientation applied, ≤ 4096 px, page long
  side 842 pt, opaque images embedded as JPEG), split (ranges), reorder / rotate / delete, and a
  one-pass **organise** (any mix of reorder, rotate, delete, extract). Background queue, per-page
  cancel and progress, sources opened read-only, outputs must not exist and are deleted on cancel
  or failure; permissions that forbid page assembly answer `unsupported`. Capabilities report
  merge, split, reorder, rotate, deletePages.
- **Pigeon amendment** (own block, lead-approved): `PdfPagePlanMsg`, `PdfOrganiseRequestMsg`,
  `PdfOrganiseHostApi.organise`; jobs share `PdfToolsHostApi.cancel`; progress events carry
  `tool: reorder`.
- **Dart API** (`danaview_pdf/lib/src/pdf_tools.dart`): `PdfPageTools` (merge, split, reorder,
  rotate, deletePages, organise) returning `PdfToolJob` (id, progress stream, result, cancel);
  shared validation (`invalidArgument` before the engine), `parsePageRanges`, `rangesEvery`,
  `reorderPlan` / `rotatePlan` / `deletePlan`, `canOrganise(tools)`.
- **UI** (`danaview_documents/lib/src/pdf/organiser/`): the page organiser (thumbnail grid from the
  viewer's thumbnail API, selection, drag to reorder with pointer or long press, screen-reader
  move/rotate actions, toolbar Select all / Rotate / Delete / Extract / Split, Save), the Split
  sheet (ranges, every N pages), the merge screen (order, remove, Add files picker, passwords) and
  the progress sheet with Cancel. Entry points: the PDF viewer's "Organise pages" button and
  "Merge with…" menu item (`PdfToolsScope`), a PDF's file menu ("Organise pages", "Merge with…",
  `FileAction.organisePages` / `mergeWith`), and the multi-select "Merge into PDF".
- **Saving:** results are imported as NEW files next to the original (`Report (edited).pdf`,
  `Report (pages 1–3).pdf`, `Report (merged).pdf`), linked/incoming files into `Imported`. "Replace"
  only for a Danaview folder file: `LibraryWriter.replaceEntryFile` copies the finished file into an
  `imports/` part and renames it over the entry's file (same id, name, folder, favourite, refs;
  crash-tested at every step).

**Tests.** XCTests for every operation on macOS and the iOS Simulator (`run_xctests.sh macos |
ios-sim`, iPhone 17): text stays selectable after merge, split and organise (PDFKit finds and
selects each page's token), sources unchanged, cancel/failure leave no file, HOM-27 fixtures
(200 pages + `/Rotate` partner) keep text and rotation; glue tests through Pigeon. Dart: API
contract with fake host APIs, organiser/merge widget tests, save rules over a real library, the
280/375/1280 px × 0.85/1.35 overflow and a11y matrix, root S4 wiring test.

**Android contract for Windows' HOM-28A** (PdfBox-Android 2.0.27.0 per HOM-27), in
`android/.../pdf/tools/PdfPageTools.kt` (rule 27's tool directory):
- Implement `PdfToolsHostApi.merge / split / reorder / rotate / deletePages` and register
  **`PdfOrganiseHostApi`** (`organise`) in `DanaviewPdfPlugin.kt`; organise jobs use the same job
  registry so `PdfToolsHostApi.cancel(jobId)` stops them.
- Every request: open inputs read-only (`PdfToolInputMsg.password` for encrypted files; a missing or
  wrong one → `passwordRequired`); each output path must not exist (`invalidArgument`) and its
  folder must (`notFound`); write each output once at the end; on cancel (poll per page) or failure
  delete every output and answer `cancelled` / a typed code; reply
  `PdfToolResultMsg(outPaths, pageCounts, sizesBytes)` in request order; emit `toolProgress` events
  (`jobId`, `fraction` 0…1, `pagesDone`, `pagesTotal`; organise uses `tool: reorder`).
- Semantics (match `PdfPageToolsCore.swift`): merge needs ≥ 2 inputs, keeps the first PDF's metadata,
  `isImage` inputs become one page each (EXIF orientation applied, longer side 842 pt, ≤ 4096 px,
  opaque → JPEG); split writes `ranges[i]` (`[start, end)`, may overlap) to `outPaths[i]`; reorder's
  `order` is a permutation; rotate adds `degrees` (multiple of 90, may be negative) to the pages'
  `/Rotate`; delete keeps ≥ 1 page; organise writes `pages` in order, each `rotation` added, pages not
  listed dropped, no page twice, ≥ 1 page. Text must stay text (page content streams copied, never
  rasterised). Respect "no page assembly" permissions with `unsupported`.
- Report merge, split, reorder, rotate, deletePages in `capabilities().tools`: the Android UI
  (viewer button, file menu, Merge into PDF) appears only then; Dart already validates requests and
  handles everything else.

**Open.** ~~An encrypted source's output is written without encryption~~ **fixed in HOM-29**
(owner-approved recommendation): merge (its first encrypted input's password), split and organise
write their output with PDFKit's user + owner password options set to the password the source was
opened with, as compress does (`PdfOutputEncryption`, `Tests/Tools/Core/PdfPageToolsEncryptionTests`,
macOS + iOS Simulator). The output's owner password becomes that password too; a source that
opens without a password (permission restrictions only) is written as PDFKit does by default.
HOM-28A must do the same (PdfBox: `StandardProtectionPolicy(password, password, permissions)` on
the output when the input was encrypted). Very large merges are built in memory by PDFKit.
Real-world PDFs to be measured on a device in S4-Q. Android HOM-28A.

## S4: HOM-29 annotate (Mac half, 2026-10-30, branch `s4-hom29`)

**Built.** Behind `DANAVIEW_FILES_HOME` (defaults unchanged), where the platform reports
`PdfTool.annotate` (PDFKit on iOS and macOS; Android once HOM-29A lands; never Windows / Linux).
- **Viewer mode** (`danaview_documents/lib/src/pdf/annotate/`, `PdfViewer`): "Annotate" in the PDF
  viewer's top bar (with a `PdfToolsScope` whose environment has an annotate engine). The same
  native view stays (the toolbar is added under it); the top bar becomes "Annotate" with Undo, Redo
  and Save; the Cinema B toolbar has capsule tools Select / Pen / Text / Eraser (only the active
  tool is red), then per tool: Highlight / Underline / Strike through for the text selection with
  6 markup colours; pen colours (4) and widths (1.5 / 3 / 6 pt); text colours; the eraser hint; and
  Edit text / Delete for a selected mark. Swatches are neutral discs with a check, widths neutral
  dots on a raised tile; 44 pt targets, labels, no hover / press tints, icon-only below 600 px.
- **Model** (`PdfAnnotateModel`): the session's items with undo / redo (history of immutable lists,
  200 steps), selection, tool and look; dirty while it holds marks. `PdfAnnotateSession` pushes the
  mode and the items to the native preview in order and turns viewer events into edits (stroke →
  ink in the pen look; tap → select / place or edit a text box / erase by tool; markup → one
  annotation per page, one undo step).
- **Native preview** (`darwin/Classes/Annotate/PdfAnnotateView.swift`): the session's items are
  PDFKit annotations on the viewer's in-memory document (read-only, removed when the mode ends or
  the view goes; the file is never written; thumbnails and search use their own opens). Ink on iOS
  is PencilKit (`PKCanvasView` over the pages, light appearance so ink isn't inverted): Pencil and a
  finger draw and two fingers scroll / zoom, or a finger scrolls when the iPad prefers Pencil-only
  drawing; each finished stroke goes to Dart in page space and stays on screen until its annotation
  is shown. macOS: a pointer overlay (scroll and magnify pass through). Taps are hit-tested against
  the session's items only; the file's own annotations show and are never touched.
- **Saving** (`savePdfAnnotations`): "<name> (annotated).pdf" as a NEW file through the HOM-28
  `PdfResultSink` (next to the original; `Imported` for linked / incoming files); "Replace" offered
  only for a Danaview folder file (then the viewer reopens it). Progress sheet with Cancel; errors
  are calm toasts ("This PDF doesn’t allow annotations."). Leaving with unsaved marks asks
  ("Discard annotations?") from the bar's close, the viewer's back and the system back.
- **Writer** (`PdfAnnotateCore.swift`, Flutter-free): real PDF annotations (Highlight / Underline /
  StrikeOut with one quadrilateral per line, Ink with one path per stroke and `/BS` width, FreeText
  with font and colour and a height fitted to its text, Text notes), so other apps can edit them;
  off the main thread on its own open; cancel polled per page and before / after the write; only
  `outPath` is written, once, and deleted on cancel or failure; the source is opened read-only;
  `allowsCommenting` is required (else `unsupported`). Encrypted in → encrypted out with the
  password it was opened with (`PdfOutputEncryption`, shared with the page tools).

**API (HOM-29 Pigeon amendment, own block, lead-approved).** `PdfAnnotateInputMsg` (select, ink,
text, erase), `PdfAnnotateModeMsg`, `PdfAnnotateItemMsg` (id + annotation or stamp),
`PdfPageRectsMsg`, `PdfAnnotateSaveRequestMsg`; `PdfAnnotateHostApi.setAnnotateMode(viewId, mode?)`,
`showAnnotations(viewId, items, selectedId?)`, `selectionLines(viewId)`, `save(request)` (a tool job,
`tool: annotate`, cancelled by `PdfToolsHostApi.cancel`); `@FlutterApi PdfAnnotateEventsApi.inkStroke
(viewId, pageIndex, points)` and `tapped(viewId, pageIndex, x, y, itemId?)`. The frozen
`PdfToolsHostApi.annotate` is the same save without stamps and burn-in. (Adding the enum renumbered
the generated codec's type ids; Dart, Swift and Kotlin were regenerated together.) Dart
(`danaview_pdf`): `PdfAnnotation` (`.markup`, `.ink`, `.freeText`), `PdfAnnotationKind`, `PdfStamp`,
`PdfAnnotateItem`, `PdfAnnotateMode` / `PdfAnnotateInput`, `PdfPageRects`, `PdfAnnotateEvent`
(`PdfInkStrokeEvent`, `PdfAnnotateTapEvent`), `PdfAnnotateEngine` (setMode, show, selectionLines,
events, save), `PlatformPdfAnnotateEngine`, `validateAnnotateSave`. `danaview_documents`:
`PdfAnnotateModel`, `PdfAnnotateSession`, `PdfAnnotateToolbar`, `savePdfAnnotations`,
`annotatedPdfName`, `PdfToolsEnvironment.annotate`, `PdfViewer.annotateTextPrompt` /
`chooseSaveMode`. App wiring: `PdfToolsEngine.annotate` (`PlatformPdfAnnotateEngine` on iOS, macOS,
Android), passed to the environment.

**Hooks for HOM-30 (sign).** Build on these instead of new native code:
- `PdfStamp(pageIndex, rect, imagePath, rotationDegrees)` — an image (PNG transparency kept, JPEG)
  filling `rect` in page space, turned clockwise around its centre. Preview it in the viewer as a
  session item: `PdfAnnotateItem.stamp(id, stamp)` through `PdfAnnotateEngine.show` (hit tests
  answer its id, so tap-to-select / delete work; moving and resizing are HOM-30's UI, by replacing
  the item).
- `PdfAnnotateEngine.save(input, annotations:, stamps:, burnIn:, outPath:)`. Without `burnIn` a
  stamp is a Stamp annotation whose appearance is the image (movable in other apps). With `burnIn:
  true` the request's annotations and stamps are drawn into the page content
  (`PdfAnnotateCore.burn`: the page is redrawn by Quartz into a one-page PDF, which keeps text as text,
  then the page's boxes, rotation and its own annotations are carried over and the outline and link
  destinations re-pointed to the new page); the file's own annotations stay annotations. HOM-30's
  `PdfToolsHostApi.sign(PdfSignRequestMsg)` maps to `save(stamps: request.stamps, burnIn: true)`
  (`PdfAnnotator.save` / `PdfAnnotateCore.annotate`), so `Sign/PdfSigner.swift` only routes.
- Burn-in needs `allowsDocumentChanges` (else `unsupported`); tested: stamp and ink pixels in the
  content, no new annotation, text searchable and selectable, crop box, rotation, outline kept.

**Tests.** XCTests (`Tests/Viewer/run_xctests.sh macos | ios-sim`, 61 on macOS, core 43 on the
iPhone 17 simulator, iOS 26.5): every kind round-trips (types, quadrilaterals, colours, paths and
width, text, fitted box) and stays editable (changed and removed as objects; a second writer keeps
them); markup and ink are visible; text stays selectable and searchable; the file's own annotations
stay (own earlier save + the HOM-27 `annotated_2p` fixture); encrypted in → encrypted out (needs the
password, opens with it); cancel at every report leaves no file; bad requests write nothing and
never overwrite; stamps kept with their image and transparency; burn-in; hit tests and selection
lines; glue (`Tests/Annotate/Glue`): capabilities, save and the frozen annotate over Pigeon, cancel →
`cancelled` and no file, annotate mode on a real `PDFView` (preview on the in-memory document,
selection mark, hit tests, selection lines, ink overlay → `inkStroke` in page space, mode end removes
everything, the file untouched); page tools' encryption (3). Dart: `danaview_pdf/test/annotate`
(wrapper: messages, events per viewer, stamps / burn-in, validation, progress, cancel, missing
API); `danaview_documents/test/pdf/annotate` (model: undo / redo, steps, selection, history cap,
names; viewer: entry visibility, same native view, tool → mode, ink, markup per page in one step,
text boxes place / edit / remove, select + delete, eraser, Save new file with the password, Replace
reopens, dismissed choice, Cancel, unsupported error, discard prompt from the bar, the back and the
system back, refused mode; the 280 / 375 / 1280 px × 0.85 / 1.35 overflow, 44 pt and label matrix);
`test/v12/wiring/s4_annotate_wiring_test.dart` (flag off, engines per platform, visibility, a real
library save next to the original with its bytes unchanged); surface and architecture tests updated
(the annotator is no longer a placeholder; the core is Flutter-free; tests write PDFs only through
the tools, rule 27).

**Android contract for Windows' HOM-29A** (PdfBox-Android 2.0.27.0 per HOM-27, which measured all
six kinds with appearances on `annotated_2p`), in `android/.../pdf/annotate/` (rule 27's tool
directory):
- Implement `PdfToolsHostApi.annotate` and register **`PdfAnnotateHostApi`** in
  `DanaviewPdfPlugin.kt`; `save` jobs use the same registry as the tools (`cancel(jobId)` stops them,
  polled per page) and emit `toolProgress` with `tool: annotate`. Open the input read-only with
  `PdfToolInputMsg.password` (missing / wrong → `passwordRequired`); `outPath` must not exist
  (`invalidArgument`) and its folder must (`notFound`); write once at the end; on cancel or failure
  delete it. Reply `PdfToolResultMsg([outPath], [pages], [size])`. `AccessPermission.canModifyAnnotations()`
  false → `unsupported`; burn-in also needs `canModify()`.
- Annotations as real PDF annotations with appearance streams (`PDAnnotationTextMarkup` Highlight /
  Underline / StrikeOut with `/QuadPoints` per rect, `PDAnnotationInk`-equivalent `/InkList` per
  stroke with `/BS /W`, `PDAnnotationFreeText` with `/DA` 14 pt in the colour and a height fitted to
  the text from the rect's top edge and width, `PDAnnotationText` notes); geometry is page space
  with the origin at the crop box's bottom-left (add the crop box origin). Colour 0xAARRGGBB.
  Stamps: a `/Stamp` with the image as its `/AP`; `burnIn`: draw the annotations and stamps into
  the page content (`PDPageContentStream` append mode with a saved graphics state), keep the page's
  own annotations, boxes and rotation. Text stays text. An encrypted input → the output encrypted
  with its password (`StandardProtectionPolicy(pw, pw, perms)`).
- Annotate mode for the texture view: `setAnnotateMode(viewId, mode?)` (null removes the preview),
  `showAnnotations(viewId, items, selectedId?)` drawn into the rendered tiles (the file is never
  written), `selectionLines(viewId)` (line rects of the selection, grouped by page), and the events:
  call `PdfAnnotateEventsApi.inkStroke` with page-space points for each finished stroke (finger or
  stylus; two fingers scroll) and `tapped(viewId, page, x, y, itemId)` with the session item under
  the tap (hit test: markup rects, ink within ~12 dp, boxes). Report `PdfToolKindMsg.annotate` in
  `capabilities().tools` only when both the viewer mode and the save work: the Dart UI (the viewer's
  "Annotate") appears then; Dart already validates saves and owns undo / redo and the save flow.

**Checked on the iPhone 17 simulator** (iOS 26.5, a throwaway harness app around `PdfViewer`):
the file's own annotations show; "Annotate" enters the mode on the same view; a finger stroke draws
live with PencilKit and becomes an ink mark; Undo / Redo remove and restore it; Save wrote
"Sample (annotated).pdf" (re-read on the Mac: the original's 7 annotations plus one Ink, the original
unchanged); Back with unsaved marks asks "Discard annotations?".

**Open.** Ink on an iPad simulator was NOT checked: the simulator tool was not granted access to an
iPad (iPad Air 13-inch M4 / M2) in this session; the iPad path (PencilKit with Pencil-only drawing,
a finger scrolling) needs a check in S4-Q, with Apple Pencil and pressure on a real iPad. Text boxes are placed
unrotated in page space (on a rotated page the text turns with the page). PencilKit strokes become
plain ink paths (pressure / tilt widths are not kept). No file-menu "Annotate" entry (the viewer is
the way in). Moving or resizing a mark after placing it is not offered (delete and redo).

## S4: HOM-30 sign (Mac half, 2026-10-30, branch `s4-hom30`)

**Built.** Behind `DANAVIEW_FILES_HOME` (defaults unchanged), where the platform reports
`PdfTool.sign` (PDFKit on iOS and macOS; Android once HOM-30A lands; never Windows / Linux).
Visual signatures (an image, not a certificate, §8.6).
- **Saved signatures** (`danaview_documents/lib/src/signatures/`): `FileSignatureStore` keeps one
  transparent PNG per signature in `<app support>/signatures/` (a sibling of the library root
  `DanaviewLibrary` / `library`, never inside the Danaview folders, so never in the library, the
  Files app or a share); the folder is marked excluded from backups (`NativeBackupFlags`, iOS and
  macOS). Names carry the kind and time (`sig-<µs>-drawn|typed|imported.png`), the size comes from
  the PNG header, writes are temp + rename. At most 10: the 11th is refused with a sentence (never a
  silent delete). List (newest first), use again, delete one, delete all. No print / debugPrint,
  `toString` shows only the id (rule 30).
- **New signature** sheet (kit sheet, segmented Draw / Type / Import): **Draw** on a paper pad
  (Flutter canvas, an eager pan so the sheet never scrolls while drawing, quadratic-curve smoothing,
  round caps), ink black or dark blue, Undo stroke and Clear; **Type** the name in Caveat, Pacifico
  or Playfair Display italic, the OFL fonts the app already bundles in `danaview_editor_fonts`
  (passed in by the app wiring, so `danaview_documents` takes no editor dependency; the fallback
  with none is the app font Figtree in italic), each previewed on paper; **Import** a photo through
  the system photo picker (the file picker on macOS), decoded at ≤ 1600 px, the background removed
  in a background isolate (Otsu's split of the luminance, the threshold halfway between ink and
  paper, a soft alpha edge; the ink keeps its own colour) and cropped to the ink, with "no
  signature found" / "background too dark" sentences; the staged photo is deleted at once. Drawn
  and typed signatures render at 3× and are cropped to the ink.
- **Sign mode** (`danaview_documents/lib/src/pdf/sign/`, `PdfViewer`): "Sign" next to Annotate
  in the viewer's top bar ("Sign…" in its menu under 360 px, so the bar keeps 44 pt buttons) and
  "Sign…" in a PDF's file menu (`FileAction.signPdf`, `signPdfHandlerProvider`; opens the viewer
  straight in sign mode through `PdfToolsScope.startWith`). The same native view stays; the top bar
  becomes "Sign" with Undo, Redo and Save; the toolbar has "New", "Saved signatures" and the saved
  signatures in one sideways-scrolling strip (the chosen one has a check) and a hint line. The
  newest saved signature is ready, or "New signature" opens. A tap on the page places the chosen
  signature centred there (≤ 180 × 90 pt, ≤ 40 % of the page width, aspect kept, inside the page,
  upright on a page shown turned: footprint swapped and the image turned back by the page's
  rotation), selects it and shows its neutral round handle; a tap on a placed one selects it; drag
  it to move, drag the handle to resize (native, live, aspect kept, on its page), Delete removes
  it; any number of pages and places; every edit is an undo step (`PdfSignModel`, 200 steps).
  Leaving with placed signatures asks "Discard signatures?" (bar close, viewer back, system back).
  A signature on the open PDF can't be deleted from the saved list until it's off the page.
- **Saving** (`savePdfSignatures` over HOM-29's `savePdfAnnotations`): `PdfAnnotateEngine.save
  (stamps:, burnIn: true)` into "<name> (signed).pdf" as a NEW file through the HOM-28
  `PdfResultSink` (next to the original; `Imported` for linked / incoming files); Replace only for
  a Danaview folder file (then the viewer reopens it); progress "Signing" with Cancel; calm toasts
  ("This PDF doesn’t allow changes, so it can’t be signed."). An encrypted source keeps the
  password it was unlocked with and the output stays encrypted (HOM-29's rule).
- **Native** (`darwin/`): `Sign/PdfSigner.swift` routes the frozen `PdfToolsHostApi.sign` to the
  annotate save with `burnIn: true` and reports `sign` in the capabilities; `Sign/PdfSignCore.swift`
  (Flutter-free) is the move / resize / handle geometry; `Annotate/PdfAnnotateView.swift`'s new
  `place` input: taps like select, a pan that starts on the selected stamp moves it and one on its
  handle (22 pt disc at the lower trailing corner on screen, 44 pt target) resizes it, live on the
  preview (the scroll view's pan is held off during the drag on iOS; an `NSPanGestureRecognizer`
  on macOS), reported once at the end. `PdfAnnotateCore.drawImage` now swaps a quarter-turned
  stamp's sides so it fills its rect (what the viewer hit-tests is what is drawn).
- **Settings › Privacy**: "Saved signatures" (how many on this device) and "Delete all saved
  signatures" (asks first), shown where the store is wired and sign is reported
  (`appSettingsSectionsFor`, `SavedSignaturesPrivacyRows`).

**[VERIFY: HOM-30] result: verified.** "Stamp annotation with the signature image, burned into the
page on save" holds on PDFKit: the stamp is drawn into the page content by Quartz
(`PdfAnnotateCore.burn`, HOM-29's hook) and no annotation is left. XCTests
(`Tests/Sign/Core/PdfSignCoreTests.swift`, macOS + iPhone 17 simulator): Quartz's own renderer
(`CGPDFDocument`, no PDFKit, as another viewer) draws the signature from the page content on every
signed page (ink in, transparency kept, unsigned pages untouched) and the raw page dictionaries
carry no `/Stamp` (no annotation at all on a page without its own); page text stays selectable and
searchable under the signature; the page's own Ink and Text (+ Popup) annotations, crop box, media
box and `/Rotate` 90 are kept and the outline still points at the signed page; a quarter-turned
signature on a rotated page fills its rect upright; encrypted in → encrypted out (locked, opens
only with the password, signature burned in under it); a cancel after any progress report and bad
requests (missing image, page out of range, empty rect, output = input) leave no file; the source is
never written. Glue (`Tests/Sign/Glue/`): capabilities list sign; the frozen `sign` writes a new
file with no annotation, rejects an empty request and an existing output, cancels through
`PdfToolsHostApi.cancel` with no file; the `place` input on a real `PDFView` shows the dashed mark
and the handle disc for the selected stamp only, moves and resizes it (aspect kept, anchor kept),
leaves other drags to the view, reports `itemMoved` once per drag, restores a cancelled drag, and
removes everything when the mode ends (the file untouched).

**API (HOM-30 Pigeon amendment, own block, to be lead-approved with the merge).** Appended only
(no codec id or enum index moved): `PdfAnnotateInputMsg.place` and `@FlutterApi
PdfAnnotateEventsApi.itemMoved(viewId, itemId, pageIndex, PdfRectMsg rect)`; Dart, Swift and Kotlin
regenerated together. `danaview_pdf`: `PdfAnnotateInput.place`, `PdfStampMovedEvent`,
`PdfStamp.withRect` and value equality. `danaview_documents`: `SignatureStore` (abstract) /
`FileSignatureStore` (`inAppSupport`, `maxCount` 10, `SignatureStoreFullException`),
`SavedSignature`, `SignatureKind`; `showSignatureCreateSheet`, `SignatureCreatePanel`,
`SignatureFont`, `signatureFallbackFont`, `SignatureImageMaker`, `SignaturePhotoPicker`;
`signature_image.dart` (`cleanSignaturePhoto`, `otsuThreshold`, `cropToInk`,
`renderDrawnSignature`, `renderTypedSignature`, `encodeSignaturePng`, `decodeSignaturePhoto`);
`SignaturePad`; `SignatureStrip`, `showSavedSignaturesSheet`, `SavedSignaturesSettingsSection`;
`PdfSignModel`, `PdfSignSession`, `PdfSignToolbar`, `savePdfSignatures`, `signedPdfName`;
`PdfToolsEnvironment.signatures / signatureFonts / pickSignaturePhoto`, `PdfToolsScope.startWith`
(`PdfViewerStartTool.sign`); `savePdfAnnotations(newName:, progressTitle:)`. `danaview_library`:
`FileAction.signPdf`, `fileActionsFor(canSign:)`. `danaview_features`: `signPdfHandlerProvider`.
App: `signatureStoreProvider`, `signaturePhotoPickerProvider`, `pdfSignatureFonts`,
`runPdfSign`, `withPdfTools(startWith:)`, `openDocumentViewer(startWith:)`,
`pdfToolsOverrides(support:, signatures:)`.

**Tests.** XCTests: `run_xctests.sh macos` 73 (sign core 9, sign glue 3; the HOM-24 glue test now
expects sign among the tools and no placeholder), `ios-sim` 52 on the iPhone 17 simulator, iOS 26.5 (core incl.
sign), `ios-typecheck`. Dart: `danaview_pdf/test/annotate` (place input, `itemMoved` → stamp move
per viewer, stamp equality, no path printed); `danaview_documents/test/signatures` (store on a real
folder: add / list / delete / delete all, cap, PNG only, app-private path beside the library root,
backup exclusion once, no partial file, nothing logged; images: background removal, soft edge, no
ink / no paper, crop, smoothing, real PNG rendering of drawn and typed signatures and photo decode;
sheets: Draw / Type / Import, the fallback font, the full store, Cancel, saved list with in-use
rows, delete all, Settings rows; 280 / 375 / 1280 × 0.85 / 1.35 overflow + 44 pt + labels);
`test/pdf/sign` (model: placement size / aspect / clamping / upright rotation, move, resize,
delete, multi-page, undo / redo, paths in use, names, hints; viewer: visibility, same native view,
place input, newest signature ready, New signature when none (real rendering), place / select /
move / resize / delete / several pages / rotated page / undo / redo, Save burn-in with the password
and the name, Replace reopens, dismissed choice, Cancel, unsupported error, the discard prompt, the
file menu's start in sign mode, in-use signatures, the 280 / 375 / 1280 × 0.85 / 1.35 matrix);
`pdf_surface_test` (signer landed, amendment declared, sign core Flutter-free);
`danaview_library/test/actions` (Sign… placement); `test/v12/wiring/s4_sign_wiring_test.dart`
(flag off, store per platform and path, fonts, visibility of Sign / Sign… / Settings rows, a real
library save of "Report (signed).pdf" next to the original with its bytes unchanged).
`scripts/ci/v12/home_preservation.sh` run (library and file-action code touched).

**Android contract for Windows' HOM-30A** (PdfBox-Android 2.0.27.0 per HOM-27):
- Save: nothing new beyond HOM-29A's `PdfAnnotateHostApi.save` with `burnIn: true` and image stamps
  (draw each `PdfSignatureStampMsg` image, PNG alpha kept, into the page content with
  `PDPageContentStream` in append mode with a saved graphics state; geometry in page space from the
  crop box's bottom-left; `rotationDegrees` clockwise around the rect's centre, and a quarter turn
  (90 / 270) draws the image with its sides swapped so it fills the rect, as Apple does). Route the
  frozen `PdfToolsHostApi.sign(PdfSignRequestMsg)` to the same write (`burnIn: true`, no
  annotations; empty stamps → `invalidArgument`). No `/Stamp` annotation may remain; the page's own
  annotations, boxes and `/Rotate` stay; text stays text; encrypted in → encrypted out
  (`StandardProtectionPolicy(pw, pw, perms)`); `canModify()` false → `unsupported`; cancel polled
  per page, no file left.
- The texture view's `place` input (`PdfAnnotateInputMsg.place`): taps as `select` (report the page
  point and the session item under it); for the selected stamp item draw a dashed mark and a
  neutral handle disc (22 dp, light fill, grey hairline; no accent colour) at its lower trailing
  corner on screen; a one-finger drag that starts on the stamp moves it, one that starts within
  22 dp of the handle resizes it with the opposite corner fixed and the aspect kept (shorter side
  ≥ 12 pt), both clamped to the page and shown live; on the drag's end call
  `PdfAnnotateEventsApi.itemMoved(viewId, itemId, pageIndex, rect)` once; other drags scroll.
- Saved signatures need nothing native: the Dart store is in `filesDir/signatures` (the app support
  folder). **Exclude it from Android Auto Backup** (`full-backup-content` /
  `data-extraction-rules`: `<exclude domain="file" path="signatures/"/>`), and keep the photo
  picker path (`NativePickers.pickPhotos(filter: photos, limit: 1)`) working.
- Report `PdfToolKindMsg.sign` in `capabilities().tools` only when the save and the place input both
  work: the viewer's "Sign", the file menu's "Sign…" and the Settings rows appear then.

**Open.** The native drag on iOS (the `UIPanGestureRecognizer` path with the scroll view's pan held
off) is covered by the shared session code tested on macOS and by the iOS type-check, but was not
driven by hand on the simulator in this session; check it (and Apple Pencil on an iPad) in S4-Q,
with real photos of signatures (only generated images here). The handle keeps the size it had at
the zoom when it was shown (it is redrawn on the next preview). Signatures can't be rotated by the
user (upright only; the stamp's `rotationDegrees` follows the page). Android HOM-30A.

## Spikes

| Spike | Result | Open |
|---|---|---|
| AIS-42 Genkit | **No-go**: `danaview_ai_genkit` not created; providers stay on the own adapters (`ai-studio/spikes/AIS-42-genkit.md`) | ARCH V2-203 to record the no-go |
| AIS-44 diarization (Mac half) | Models go (TitaNet-small + pyannote 3.0 int8, RTF 0.094, overlaps kept); **iOS size no-go** with stock sherpa-onnx (+26 MB) (`ai-studio/spikes/AIS-44-diarization.md`) | Owner: Core ML conversion spike (needs coremltools) vs slim build vs +26 MB; TitaNet licence; model hosting; real-speech eval clips. Android half **GO** (87fef930, report §10): matches the Mac's DER |
| HOM-27 Android PDF write | **Decided**: PdfBox-Android 2.0.27.0 (route b), +2.0 MB, every operation passes on API 28–37 (`files-media-home/spikes/HOM-27-android-pdf-write.md`) | |
| VED-33A face tracking (Android) | **Done** (f256d500, `spikes/face_android/REPORT.md`): MediaPipe Tasks Vision 0.10.35, +5.0 MB arm64, the same library as iOS; LiteRT 2.3.0 fallback; ONNX Runtime no-go on size; synthetic heads for committed landmark dumps (no landmarks of the real Pexels people kept) | VED-33 (iOS half) in S8 |
| VED-33 | Waits for VED-33A | |

## Open follow-ups
<!-- EXTENDED: AIS-24 -->
- **BLOCKING handoff to the Windows lane, AIS-24 Android half (2026-11-23): the Android plugin does not compile on `v1.2-wip`.** The Mac lane regenerated Pigeon, so `pigeon/EngineApi.g.kt` now has `MediaPickKindMsg.FONT(5)`, but `platform/MediaPicker.kt` (owned by AIS-24, Android files are Windows-only) still lacks it: `PickPlan.kindOf()` is an exhaustive `return when (kind)` over VIDEO, AUDIO, IMAGE, LUT and SUBTITLE with no `FONT` branch (compile error), and `MIME_TYPES` has no FONT entry. Windows, before `v1.2-wip` is next merged into `main`: (1) add `MediaPickKindMsg.FONT -> ext == "ttf" || ext == "otf"` to `kindOf()`; (2) add `MediaPickKindMsg.FONT to listOf("font/ttf", "font/otf", "font/sfnt", "application/x-font-ttf", "application/x-font-otf", "application/font-sfnt", "application/octet-stream")` to `MIME_TYPES` (SAF `OpenDocument`; Dart still checks the extension); (3) add the native type-list tests under `android/src/test/kotlin/com/vecvel/danaview/editor/engine/fontpick/` (FONT's MIME list is exactly that list; `kindOf(FONT)` accepts `.ttf`/`.otf` in any case and rejects `.ttc`, `.woff`, `.zip` and no extension; a FONT request never uses the photo picker); (4) extend `PickerIntentTest` with a FONT plan if it enumerates kinds. Until then `main` must not take `v1.2-wip`.
- **CI on hosted macos-26 (2026-10-23):** the self-hosted Mac runner was never registered, so iOS/macOS jobs queued forever; they now run on GitHub's free hosted macOS (golden jobs too: goldens are rendered on macOS). Still red, tickets:
  - FIX-CI-1 (iOS RunnerTests): `ChannelRoundTripTests.testCapabilitiesRoundTripWithThePlaceholderEngine` and `testPlaceholderServicesFailWithNotSupportedOnDevice` fail on the hosted runner (the cause is hidden by `-quiet`; run without -quiet first).
  - FIX-CI-2 **FIXED** 2026-10-23 (6890d05 on editor-wip, merged forward): the Silero VAD ran with the job's thread count; on a busy or oversubscribed CPU the spinning threads made it 300-500x slower (a real product bug on device too). It now runs single-threaded, the fastest setting measured. CI whisper-host is green on all 4 legs. Follow-up (low): cap the whisper TEST default of 4 threads to the core count on the 3-vCPU macOS runner. Was: `Detect.vad_locates_the_first_speech` and `Real.silero_vad_transcription_and_detection` run 300-500x slower than on Linux (204 s vs 0.6 s; 639 s vs 17 s), CPU path, Metal off. Check the macOS test build's optimisation flags and the NEON/Accelerate paths; it may affect iOS Auto captions.
  - The free plan allows 5 concurrent macOS jobs; a full run uses 6.
- FIX-S1R-1 (INT-05 / release integration, AIS-41): `ios/fastlane/Fastfile` `flutter_ipa` and `android/fastlane/Fastfile` `flutter_aab` pass no release dart-defines (`DANAVIEW_EDITOR`, `DANAVIEW_AUTO_CAPTIONS`, the slice's 1.2.0 flags) and default the build number to 1 / a timestamp / next TestFlight instead of the pubspec; blocks signing through any lane (manual commands in `qa/S1-QA.md` §Signing). S1 candidate commit: `f865874` signed at `1.0.0+1`.
- `legalEffectiveDate` to the S1 candidate's date, owner review of the privacy wording (Q-S1) and the store answers for M-Lab: at S1-R.
- No CI path filter runs `packages/danaview_data` tests (low; review finding).
- `cue_list_performance_test` (8 ms budget) is flaky under `-j 2` on the 8 GB Mac; passes alone.
- Owner questions Q-A1…Q-A10 (ARCH v1.2 §16) still open; recommendations used as working defaults.
- **DV_PERF_STRICT on Android (CI round 6):** every absolute timing, frame-count, throughput or GPU-speed limit in the Android instrumented and JVM unit tests, and the ±25 % export bitrate of the conformance / preset_matrix suites, applies only with `DV_PERF_STRICT=1` (a quiet machine or a real device). Without it (the CI emulator: software GPU and AVC encoder) the limit is a 4x floor, a same-run baseline or a non-vacuity minimum (`harness/PerfGate.kt`), and the bitrate only has to be non-zero and within 0.5x–1.6x of the request (logged as `QA11|bitrate`). Correctness (wrong frames, colours, crashes) fails in both modes; no test is skipped. CI leaves it unset. `android_emulator.sh` passes it on as the instrumentation argument and as `--dart-define`; JVM unit tests read the environment variable.
  - **Strict preset matrix on a real Android device (Windows lane, the tablet):** with the tablet attached (`adb devices` lists its serial), from Git Bash at the repo root:
    `cd packages/danaview_editor_engine/example && flutter test integration_test/preset_matrix_test.dart -d <serial> --dart-define=DV_PERF_STRICT=1`
    Every `QA11|preset` row must show `bitrateStrict=true` and a `bitrateRatio` within 0.75–1.25. The whole strict device run (instrumented batches and every suite): `DV_PERF_STRICT=1 ANDROID_SERIAL=<serial> bash scripts/ci/editor/android_emulator.sh`.
- **DV_PERF_STRICT on iOS, macOS and the Dart tests (CI round 6), the same rule:** every absolute timing or throughput budget in the iOS RunnerTests (`RunnerTests/Support/PerfGate.swift`: preview patch and transient latency, compositor redraw and compose, 2,000-item build, probe, thumbnail and freeze-frame cache hits, quick hash, waveform and speech throughput, voice start latency) and in the Dart host and device tests (`_perfStrict` per file: the editor_core benchmarks, sprite prepass, name search, caption segmenter, text overlay, dry-run, regenerate sheet, photo masonry, whisper FFI, AI captions) applies only with `DV_PERF_STRICT=1`. Without it the budget is 4x as generous, or a same-run baseline (cache hit vs the miss, fragment cache vs a cold encode, compose vs a plain 1080p frame). The measurement always runs and is printed; correctness fails in both modes; no test is skipped. The shared conformance / preset_matrix bitrate rule above (±25 % only when strict, else 0.5x–1.6x) holds on iOS too. CI leaves it unset. How to set it: host Dart tests read the environment (`DV_PERF_STRICT=1 flutter test …`); device suites read `--dart-define=DV_PERF_STRICT=1`; RunnerTests read it from the test process (`TEST_RUNNER_DV_PERF_STRICT=1 xcodebuild test …`); `DV_PERF_STRICT=1 bash scripts/ci/editor/ios.sh` does both. macOS has no timing assertions (`macos/RunnerTests`). Functional deadlines (a cancel that must not wait for a blocked read, a timeout that must fire) are not perf budgets and stay absolute.
- **Export audio dropouts are never shipped (iOS, CI round 6):** an audio read with a time-pitch fault (exact-zero dropout or dropped ramp-seam crossfade) is redone up to 4 times on a fresh composition (a fresh time-pitch unit), after a 0.25/0.5/1/2 s back-off; if the last read still has one, the export fails with a retryable `decodeFailed` ("audio time-pitch fault in all 5 audio reads …", the UI's "The export didn't finish / Try again") and no file is written. A fault that every witness read reproduces at the same place (at least 4 reads, the last included; a read rejected for NaN, silence, a tap range jump or an early end is no witness) is the content (digitally gated audio, a transient on a seam) and is kept. Before, the third faulty read was shipped (run 40741900194: the ramp's tone at −18.4 dB). A read resumed after AVFoundation's hang stopped early (run 40806183679: a 9.95 s audio track under the soak's 39 s video): an AVAssetReaderAudioMixOutput whose range starts inside the timeline ends at the end of whichever track's media ends next (soak on the iOS 26.5 simulator: from 9 s it ended at 10.0 s, from 11 s and 14 s at 17.0 s, from 10 s and 18 s it delivered nothing; from 0 it reads all 39 s). A resume now reads the whole range again on a fresh reader and drops the frames already written (`ExportD7Tests.testHungMixReadPastTheEndOfATrackResumesToTheEnd`, which failed with the old resume: "ended early at 17.02 s"). A read that still ends more than 50 ms early is rejected and never shipped, not even on the last attempt.
