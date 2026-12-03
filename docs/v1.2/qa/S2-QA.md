# S2 · Photos & Files Home: gate report

Slice S2 of 1.2.0 (BUILD_PLAN v1.2 §1A). The gate has three tickets: S2-W (wiring and legal,
§Wiring below), S2-Q (slice QA, the sections it adds below §Wiring) and S2-R (release candidate).
S2-W edits only §Wiring.

## Wiring

Ticket **S2-W**, Mac lane, on `v1.2-wip`, 2026-10-22. No feature work: the S2 feature tickets'
widgets and providers are composed at the app root behind `DOVO_FILES_HOME` (default false,
never flipped in code). Integration rights: the slice's share of INT-103 (app root, router, root
pubspec) and of INT-106 (privacy and terms text).

### Files

| File | Change |
|---|---|
| `lib/wiring/files_home_wiring.dart` (new, `// OWNER: S2-W`) | The whole S2 composition: start-up overrides, the Home with its slots, opening library items, the Settings section |
| `lib/main.dart` (`// EXTENDED: S2-W`) | Adds `filesHomeOverrides(prefs:)` to the root `ProviderScope`; none with the flag off |
| `lib/router/app_router.dart` (`// EXTENDED: S2-W`) | Home route builds `appHomeScreen(…)` (the 1.1 `DovoHomeScreen` with the same arguments when the flag is off); `appSettingsSections` becomes a getter that adds Library storage only with the flag on |
| `pubspec.yaml` | Path dependencies `dovo_library`, `dovo_library_native` (already transitive; the app root now opens the store and adapts the native backup flag) |
| `packages/dovo_features/lib/src/more/about/legal_texts.dart` (`// EXTENDED: S2-W`) | S2 privacy and terms text, included only in builds with the flag (below) |
| `test/v12/wiring/s2_wiring_test.dart`, `test/v12/legal/s2_files_home_text_test.dart` (new) | Gate tests |

### What is wired (flag on)

| S2 feature | Where it is reached | Status |
|---|---|---|
| Library store (HOM-17) | Opened at start-up under `<appSupport>/DovoLibrary` (Android `filesDir/library`, ARCH §5.2) with `NativeBackupFlagPort` over HOM-02's `NativeBackupFlags` (Apple: `imports/` excluded); the Recently deleted sweep runs on open, daily while in the foreground, once on every resume, paused in the background. A store that fails to open is left out (Home keeps its 1.1 sections; library tabs show their empty states) | done |
| Thumbnails (HOM-04) | `openThumbnailService` under the cache directory, backup-excluded, trimmed on memory pressure; failure leaves placeholders | done |
| Home shell, 1.1 layout preserved (HOM-05…HOM-08) | `/` builds `FilesHome` → `DovoHomeScreen` with tabs Home, All, Videos, Photos, Playlists, Folders (+ Projects where the editor is reachable, opening the v1.1 `/projects`) | done |
| All / Videos / Folders tabs, Recently deleted (HOM-18) | `libraryFilterTabSlots`; All rows get Rename / Move / Delete through HOM-22's runner; Documents tab hidden (`documentsFilterShown = false`, S3) | done |
| Photos tab, viewer, EXIF (HOM-10, HOM-11) | Photos slot; tap opens `openPhotoViewer` over the tab's list; viewer Share hook over HOM-22's file-out port where the platform shares; Edit stays hidden (`onEditPhoto` is INT-105) | done |
| Badges (HOM-13) | Drawn by the tabs themselves | n/a (no wiring) |
| Recent photos tray (HOM-09) | Overview slot; See all bubbles HOM-09's `HomeTabRequestNotification` to the shell, which selects the tab itself (HOM-05); folder and system-photo search hits and folder favourites dispatch the same request from the slot, so the other tabs keep their state (D-1 closed) | done |
| Selection bar (HOM-12, HOM-22) | `selectionBar` slot; groups `[mediaSelectionGroup, fileSelectionGroup]`; long press on a photo selects it, tap toggles while selecting. Make video montage and Batch edit stay hidden (INT-105) | done |
| Favourites, recents, search, sort (HOM-19) | Overview: search field (hits open the entry, switch to Folders/Photos for folder/system hits, play linked videos, open the linked folder for other linked files), Favourites row, Recents section; named sorts in SharedPreferences (`PrefsSortPreferenceStore`) | done |
| Import (HOM-20) | Overview "Import" button → `showImportSheet`; `NativeImportPicker` + `NativeImportCopier` on iOS, macOS, Android; `file_selector` picker on Windows and Linux; staging under `<cache>/dovo/import_staging` (swept on start) | done |
| File actions, getting files out (HOM-22) | Row menus and the selection bar; with no viewer in S2 a document, audio or other file opens its file menu (Open in another app, Share, Save out, File info); Windows and Linux get `DesktopFileOut` over `file_selector` and the default-app launcher | done |
| Desktop photo discovery, sidebar and drop target (HOM-03) | Scanner providers self-wire; on macOS, Windows and Linux the Photos slot is `FilesHomePhotosPane`: HOM-03's `DesktopPhotoSidebarPane` (root shortcuts, inside its `DesktopFolderDropTarget`: a dropped folder becomes a photo root) beside the Photos tab from 560 px, above it in a short scrolling band when narrower; iOS and Android show the tab alone | done |
| Settings › Library storage (HOM-17) | `appSettingsSections` adds `buildLibraryStorageSettingsSection` after Privacy | done |

**Not wired in S2** (later slices, entry points hidden, not disabled): Edit photo, Batch edit, Make
video montage (INT-105, S8); viewer router and document viewers (HOM-23…HOM-26, S3); Open with and the
Share Extension (HOM-21, INT-104, S3); Search with AI (S7); Merge into PDF (`mergeIntoPdfHandlerProvider`
stays null, S4).

### Flag set of the S2 build

- S2-R passes `--dart-define=DOVO_FILES_HOME=true`, plus the v1.1 release defines
  (`DOVO_EDITOR`, `DOVO_AUTO_CAPTIONS`, v1.1 release checklist §3.2/§3.3). `DOVO_PHOTO_EDITOR`,
  `DOVO_BEAUTY`, `DOVO_AI_STUDIO` stay off.
- `documentsFilterShown` (HOM-18) stays `false` until S3.
- The S2 candidate stays at version **`1.0.0+1`** (owner decision 2026-10-22, BUILD_PLAN header):
  `pubspec.yaml` and `app_info.dart` are never bumped; S2-R builds with `--build-name=1.0.0
  --build-number=1`. (The `1.2.0+4` bump in S1's backups was reverted by the S1-R fixer.)
- With the flag off the app is the S1 app (pinned by `s2_wiring_test.dart` "flag off", INT-101's
  `flags_off_test.dart`, the S1 wiring test and HOM-15's suite).

### Privacy policy, terms and licences

`legal_texts.dart` gets constant blocks that join the documents through `if (FeatureFlags.filesHome)`
(a compile-time constant), so a build without the Home never describes it:

- **What Dovo stores on your device:** Dovo folders (imports are copies, originals never
  changed; app-private, not shown in other apps), the library database (names, sizes, dates,
  favourites, last 50 opened, sort choices, photo details read from the files), Recently deleted
  (30 days, still uses storage), thumbnails (cache, not backed up); a **Backups** paragraph: Apple
  device and iCloud backups include the library (unfinished imports excluded); Android device backups
  include it but cloud backup stops at 25 MB per app, so a larger app skips its cloud backup and the
  library moves only by phone-to-phone transfer; computers: part of any backup of the app's data folder.
- **Files and permissions:** photo library on the Home (only after "Show my photo library", limited
  and partial access honoured, read-only, the picker needs no access); Pictures folders on computers
  (read-only); saving and sharing always hand over a copy, shares are temporary.
- **Your choices:** Recently deleted Restore / Empty now and Settings › Library storage; Clear under
  Recents; photo access in system settings; uninstalling (or clearing storage on Android) deletes the
  Dovo folders.
- **Terms of Use:** new section "Dovo folders" (imports are copies; Empty now and the 30-day purge
  are permanent; uninstalling removes the folders; keep your own backups).
- **Licences:** no new entry. S2 bundles no third-party native code (PhotoKit, MediaStore, Quick Look
  thumbnailers are system frameworks; SQLite is the platform's); the new pub packages (`sqlite3`,
  `crypto`, …) reach Settings › About › Open-source licences through Flutter's generated NOTICES.
- `legalEffectiveDate` is left to S2-R with the owner (as in S1).

### Store-answer deltas (for S2-R and AIS-41)

| Store item | S2 delta |
|---|---|
| App Store App Privacy | No new data type collected: the library, database, thumbnails, favourites and recents stay on the device; photo library access is read on device only. Label unchanged by S2 (M-Lab reading from S1 still pending, Q-S1) |
| App Store review note | "The Photos tab can show the user's photo library only after they choose *Show my photo library*; importing uses the system pickers, which need no access. Limited access is honoured." |
| iOS/macOS `NSPhotoLibraryUsageDescription` and `NSPhotoLibraryAddUsageDescription` (INT-104, done 2026-10-22) | Read: "Dovo shows your photos and videos in its library and lets you edit them. They stay on your device." Add: "Dovo saves photos and videos you export or save to your photo library." Both strings in `ios/Runner/Info.plist` and `macos/Runner/Info.plist`; macOS `DebugProfile`/`Release` entitlements add `com.apple.security.personal-information.photos-library`. App Privacy stays "Data Not Collected": photo library access is read and written on the device only, nothing leaves it |
| Google Play Data safety | No data collected or shared; unchanged by S2 |
| Google Play Photo and Video Permissions declaration | New if the app declares `READ_MEDIA_IMAGES` / `READ_MEDIA_VIDEO` for the Photos tab: Play requires the declaration form (core use: media player and gallery) or the app must rely on the Photo Picker alone. Owner decision needed before the S2 Play upload |
| Android backup | `library/` is in device transfer and cloud backup today (no exclusion); see defect D-3 |

### Tests (S2-W)

`test/v12/wiring/s2_wiring_test.dart` (20 tests, green plain; 19 + 1 skipped with
`--dart-define=DOVO_FILES_HOME=true`), booting `DovoApp` with the real router over an
in-process HOM-17 fixture library:

- flag off: `filesHomeOverrides` adds nothing and never opens the library; Home is the 1.1 Home (no
  tab strip, Open file present); Settings shows Privacy and no Library storage;
- flag on, runtime: the store opens at `libraryRootIn(support, appSupport)` (`…/library` on Android);
  store, import service, native picker and copier, staging dir, prefs sort store, selection groups
  `[media, files]`, viewer share hook and `NativeFileOut` are installed; Linux gets the callback
  picker and `DesktopFileOut`; a failing store or thumbnail cache is left out; entries map to
  `PhotoMediaItem` / `VideoMediaItem` / `DocumentItem`;
- flag on, app: tabs Home, All, Videos, Photos, Playlists, Folders and no Documents; Overview keeps
  the 1.1 quick actions and shows Import and search; All lists the seeded photo, video and PDF; tapping
  the PDF opens its file menu and File info; Folders shows Dovo folders and Recently deleted; a tab
  request switches the shell to Photos; Import opens the import sheet; Settings shows Library storage
  after Privacy with the Android backup note;
- overflow: Home (Import ≥ 44 px), All, Folders, Photos and Settings at 280, 375, 1280 px × text scale
  0.85 and 1.35 with no exception.

`test/v12/legal/s2_files_home_text_test.dart` (6 tests, green plain and with the flag): content of
every block, no host named, and the blocks are in the policy and terms exactly when the build has the
flag.

Also run green: `test/v12/wiring` (S1 + S2), `test/v12/legal`, `test/v12/int101`,
`test/widget_test.dart`, `test/home_screen_test.dart`, `test/settings_account_test.dart`,
`test/editor_routes_test.dart`, `test/editor_wiring_test.dart`, `test/privacy_policy_host_test.dart`,
`test/editor_entry/legal_texts_test.dart` (304 tests; the legal tests also with the flag), and HOM-15's
`test/v12/preservation/suite_test.dart` (401 tests). `test/architecture/dependency_rules_test.dart`
fails only on rule 30 in HOM-04's Swift test (D-5, not an S2-W file). `flutter analyze --fatal-infos`
on `lib`, `test/v12/wiring`, `test/v12/legal` and `packages/dovo_features`: no issues.

Re-audit 2026-10-22 (resume): all of the above re-run green (S2 wiring and legal plain and with the flag;
the plain app tests 163; `test/v12/preservation` 528), analyzer clean. `test/v12/wiring/s1_wiring_test.dart`
pins the S1 flag set, so it runs plain only: with `DOVO_FILES_HOME=true` its three "flags default to
false" / "exactly the S1 section" checks fail by design (Library storage is then present).

Device checks — the install-and-smoke of the flag-on build on the iOS Simulator and Android
Emulator, the first-run library open (`sqlite3` against the platform SQLite) and the photo library
prompt — are **deferred: no device available** to S2-Q / S2-R. S2-W ran widget tests only.

### Defects and open items

| # | Item | Owner | Status |
|---|---|---|---|
| D-1 | The Home shell kept its selected tab private and ignored HOM-09's `HomeTabRequestNotification`. HOM-05 fixed it (backup f3401cc: `DovoHomeScreen` selects the requested tab and lets the request bubble on). S2-W dropped its keyed re-mount workaround; tab requests now switch tabs without re-mounting the Home | HOM-05 | closed |
| D-2 | `ios/Runner/Info.plist` has no `NSPhotoLibraryUsageDescription`: asking for photo library access from the Photos tab terminates the app on iOS. macOS needs the same string and the photos entitlement. INT-104 owns both and is listed under S3; S2-R needs this part first | INT-104 (FIX before S2-R) | **fixed** (INT-104-plist, 2026-10-22): iOS and macOS `Info.plist` carry `NSPhotoLibraryUsageDescription`; macOS entitlements add `com.apple.security.personal-information.photos-library`; `plutil -lint` OK. Store answer unchanged ("Data Not Collected", on-device access only). Simulator check of "Show my photo library" left to the Gate |
| D-3 | Android: `android/app/src/main/AndroidManifest.xml` declares `READ_MEDIA_VIDEO`/`READ_MEDIA_AUDIO` but not `READ_MEDIA_IMAGES` or `READ_MEDIA_VISUAL_USER_SELECTED`, so the Photos tab can't show the system photos on Android 13+. The backup rules include `filesDir/library/` in cloud backup: per CORE-28's own note, an app over the 25 MB quota fails the **whole** cloud backup (player data and profile included), not only the library; HOM-17's Settings note says only "a larger library is not in the cloud backup". ARCH §5.2 [VERIFY: HOM-17] should decide whether `library/` leaves `cloud-backup` (device transfer only) | INT-104, HOM-17, ARCH | defect |
| D-4 | No ticket places the import entry point or the search field on the Home (HOM-20's sheet and HOM-19's field have no host). S2-W puts an Import button and the search field at the top of the Overview's Recent photos slot as the S2 placement | HOM-05 / owner (placement) | open |
| D-5 | `test/architecture/dependency_rules_test.dart` rule 30 fails on `packages/dovo_library_native/darwin/Tests/Thumbnails/Core/ThumbnailCoreTests.swift:186` (a non-literal log in HOM-04's XCTest) | HOM-04 | defect |
| D-6 | The features barrel exports none of the Files & Media Home surfaces, so `lib/wiring/files_home_wiring.dart` imports `package:dovo_features/src/...` under `ignore_for_file: implementation_imports`. A public entry (for example `package:dovo_features/files_home.dart`) would remove that | INT-101 (barrel) | open, low |
| D-7 | Android SQLite for `library.db` (`sqlite3` 2.x needs a `libsqlite3.so` on Android, V-S21): if it is missing the wiring leaves the store out and the Home runs without Dovo folders. To be confirmed on the emulator | HOM-17 / Windows lane | **closed** 2026-10-22: fixed by bundled SQLite (`c2909f2`), verified by Windows on the API 35 and API 29 emulators (`742b647`) |
| — | `legalEffectiveDate`, the owner's review of the S2 wording, regenerating the hosted privacy page **from a build with the flag** (the S2 text exists only there), the Play photo-permission declaration | S2-R with the owner | open |

## Slice QA

Ticket **S2-Q**, Mac half, on `v1.2-wip`, 2026-10-22, 07:20–08:50 (tree at `5b1ebe8`, then the
backup commits `16f79b9` and later that only added S2-Q's own files). QA changed no product code;
every defect below is a FIX ticket that blocks the gate. The Android Emulator half runs on the
Windows laptop.

**Re-run 2026-10-22, 10:16–11:15 (resume, tree at `2aafc88`).** Since the first run HOM-02 / HOM-04 /
HOM-20 / HOM-22 landed fixes (placeholder lists, the rule-30 measure test, move-rename rollback,
selection-bar padding, Recent photos tray, Photos tab facts) and S2-W changed the cache root. Everything
below was re-run on that tree; the tables carry the re-run numbers. **FIX-S2Q-1 and D-5 are closed.**
FIX-S2Q-3 and FIX-S2Q-5 are still open (no `setMeta` caller; `E2eApp._boot` unchanged), so the verdict
stays red. New: FIX-S2Q-6 (low, flaky RSS test) and the S2 Home stress probe (§2a).

**Second re-run 2026-10-22, 11:37–12:21 (after the fixer round; tree at `1ec307b` plus the uncommitted
FIX-S2Q-3 / FIX-S2Q-6 work in `packages/dovo_library` and `test/v12/import`).** Fixes in the tree:
FIX-S2Q-3 (`photo_facts.dart`: the import reads size, date taken, camera and orientation from the
copy's header and writes `entry_meta` in the commit's transaction), FIX-S2Q-5 (`E2eApp._boot` adds
`filesHomeOverrides`), FIX-S2Q-2 (`checkInvariants` on the isolate writer), FIX-S2Q-6 (the RSS test
samples a child process). Every check below was re-run on that tree; the tables carry the new numbers.
**FIX-S2Q-2, FIX-S2Q-3, FIX-S2Q-5 and FIX-S2Q-6 are closed.** No new defect; one QA-tooling note (N-3).

**Gate verdict (Mac half): green.** Analyze is clean, `library.sh` passes whole (283 / 4 / 14), the
architecture test and `test/v12` pass with the flags off (1208 pass, 2 skip), HOM-15 passes with and
without the flag and its self-check bites, the S2 E2E passes every step including the viewer's File
info with camera, date taken and dimensions, and the full v1.1 iOS suite passes **with
`DOVO_FILES_HOME=true` on the wired library** (§3 batch 2, 20 of 20) as it does with the flags off.
With the flag, `test/v12` has the same 9 flag-off-only assertions that don't skip themselves (N-2, not
product defects). D-2 / FIX-S2Q-4 are fixed; D-3, D-4, D-6, D-7 and the legal items stay with S2-R
and their owners. **Android half: **green** (Windows, `f125f8c`, 2026-10-22)** (§7), so the S2-Q gate as a whole is not closed
until that half reports.

### 1. S2 packages and suites

| Package / suite | Command | Analyze | Tests |
|---|---|---|---|
| `dovo_library` (HOM-16, HOM-17, HOM-19, HOM-20, HOM-22 Dart), `dovo_search`, core photo tests | `scripts/ci/v12/library.sh` | clean | second re-run: **283 pass, 0 fail** (incl. FIX-S2Q-3's `photo_facts_test`, FIX-S2Q-2's isolate-writer invariants test, FIX-S2Q-6's child-process RSS test, all in the script's default concurrent `dart test`); search 4 and core 14 pass. (First re-run: 267 pass, 1 fail, FIX-S2Q-6) |
| `dovo_library_native` (HOM-02, HOM-04, HOM-20, HOM-22 Dart side) | `flutter analyze --fatal-infos && flutter test -j 1` | clean | second re-run: 22 pass |
| `dovo_library_native` XCTests, macOS runner | `darwin/Tests/<X>/run_xctests.sh macos` | — | re-run: PhotoLibrary 26 (10 skipped: PhotoKit, no TCC for a CLI runner), Thumbnails 34 (5 skipped), Pickers 20, ExportOut 26: all pass, no hang (FIX-S2Q-1 fixed) |
| `dovo_features` | `flutter analyze --fatal-infos` | clean | (tests live in root `test/v12`) |
| Root analyze | `flutter analyze --no-pub --fatal-infos lib test integration_test packages/dovo_features packages/dovo_library_native` (whole `test/` and `integration_test/`; `dovo_library` / `dovo_search` by `library.sh`) | clean | — |
| Root `test/architecture` + `test/v12`, flags off | `flutter test -j 1 test/architecture test/v12` | — | second re-run: **1208 pass, 2 skip, 0 fail** (11:38–11:41) |
| Root `test/architecture` + `test/v12`, `DOVO_FILES_HOME=true` | `flutter test -j 1 --dart-define=DOVO_FILES_HOME=true test/architecture test/v12` | — | second re-run: 1198 pass, 3 skip, 9 fail, the same flags-off assertions as before (`int101/flags_off_test.dart` 6, `wiring/s1_wiring_test.dart` 3: "flags default to false", "the 1.1 Home", "Settings has only the S1 section") that don't skip themselves when built with the flag (not product defects; N-2). Every S2 test passes with the flag |
| S2-Q's own tests (`test/v12/s2_qa/`, below) | inside the two rows above | clean | pass in both |
| HOM-15 preservation suite (merge gate) | `scripts/ci/v12/home_preservation.sh -j 1`; again with `--dart-define=DOVO_FILES_HOME=true` | — | second re-run: 406 pass; 406 pass |
| HOM-15 gate bites | `scripts/ci/v12/home_preservation.sh --self-check -j 1` (scratch copy, planted "Continue Watching") | — | second re-run: OK, the planted regression fails the suite (18 tests) |
| v1.1 root tests that S2 touches | `flutter test -j 1 test/widget_test.dart test/home_screen_test.dart test/settings_account_test.dart test/editor_routes_test.dart test/editor_wiring_test.dart test/privacy_policy_host_test.dart test/editor_entry/legal_texts_test.dart test/network_tools_test.dart` | — | flags off: 174 pass (re-run). With the flag: 161 pass, 13 fail in `widget_test` / `home_screen_test` (duplicate "Folders"/"Playlists" texts from the tab strip, a second `EditableText` (search), the pinned header 107 px instead of 47): these are 1.1 layout tests of the flag-off Home; the flag-on Home is HOM-15's job (N-2) |

### 2. S2 E2E on the iOS Simulator (new scenarios)

`integration_test/v12/s2/s2_files_home_test.dart` (new, `// OWNER: S2-Q`), media generated locally by
`integration_test/v12/s2/tool/make_s2_media.sh` into `build/e2e/s2_media/` (Pillow: a 2400 × 1600 JPEG
with EXIF make/model/lens/date/exposure/aperture/focal length/ISO; ffmpeg: a 4 s 1280 × 720 H.264 + AAC
clip). Nothing downloaded. Run:

```text
integration_test/v12/s2/tool/make_s2_media.sh
DV_E2E_IPHONE="iPhone 16" DV_E2E_IPHONE_RUNTIME="iOS 26.5" \
DV_E2E_EXTRA_DEFINES="DOVO_FILES_HOME=true DV_S2_MEDIA=$PWD/build/e2e/s2_media" \
  scripts/ci/editor/e2e_ios.sh --target integration_test/v12/s2/s2_files_home_test.dart iphone
```

The scenario boots the app as `lib/main.dart` does, **including `filesHomeOverrides`** (real HOM-17
store under `Application Support/DovoLibrary` with the writer on its own isolate, HOM-04
thumbnails, HOM-20 import service, HOM-22 actions). Only the system UI an integration test can't
drive is replaced at the app's own seams: the import picker stages copies into the app's staging
directory exactly as PHPicker / UIDocumentPicker do (`stagedCopy`), and the file-out port records
what the app hands to the share sheet, Save to Files and Save to Photos. First run 08:46–08:49;
re-run on `2aafc88` 10:28–10:31 with the same result on every row; **second re-run 11:47–11:51 after
FIX-S2Q-3: every row passes, the scenario passes (1 of 1, no soft failure)**. The simulator was
booted by `e2e_ios.sh` and shut down by it after each run:

| Step | Result |
|---|---|
| Home with the flag: tabs Home, All, Videos, Photos, Playlists, Folders; no Documents; the 1.1 quick actions and sections, Import and search | pass (screenshot `s2-01-home`) |
| Nested Dovo folders: Folders › New folder "Trips" › open › New folder "Japan"; path Trips › Japan | pass |
| Import: photo "From Photos" into Japan (sheet's Save to chooser), video "From Files" into Imported; library copies byte-equal to the originals; staged copies deleted | pass (86 741 B, 1 646 405 B) |
| Organise: All › video › Move to… › Trips | pass |
| Viewer: Photos tab › tap the photo opens the viewer with its name | pass |
| **Viewer File info shows the EXIF** (camera, date taken, dimensions) | **pass** on the second re-run (FIX-S2Q-3 fixed): rows Name, Taken "21 October 2026, 09:05", Camera "Dovo QA S2 Test Cam", Lens, Exposure, Dimensions "2400 × 1600 · 3.8 MP", Size, Format, Source, Added from, Added, Modified (screenshot `s2-05-photo-info`). Earlier runs: fail, no Taken / Camera / Dimensions rows. Exposure reads "1 s · ƒ/18 · ISO 100 · 26 mm" because of the fixture, not the app (N-3) |
| Share from the viewer hands over the library photo (`image/jpeg`, bytes equal) | pass |
| Video opens from All in the player and plays (duration 4021 ms, position advances) | pass |
| Selection bar: long press › Save to Files (toast "Saved a copy"), long press › Save to Photos (toast); the library file unchanged | pass |
| Delete photo and video (All › Delete › confirm); Recently deleted lists both; Restore the photo → back in Trips › Japan | pass |
| Library closed and reopened (the store half of a restart): folders, entries, Recents, Recently deleted persist; restore the video → Trips; every live entry's file present | pass |
| Originals: bytes and timestamps unchanged | pass |
| Network: HttpOverrides spy for the whole scenario, no `HttpClient` created | pass |

Result: **second re-run: 1 file, passes** (earlier runs failed only on FIX-S2Q-3). Evidence: `build/e2e/ios/6663101E-6BE7-47D4-B3B8-055700BF2E02/s2q_evidence/`
(9 screenshots, the test log with the `DV_E2E_REPORT s2:` lines).

### 2a. S2 Home stress probe (S2's share of HOM-14)

`integration_test/v12/s2/s2_home_stress_test.dart` (new, `// OWNER: S2-Q`; HOM-14 owns the 50,000-item
run). On the real S2 wiring it generates 5,000 Dovo-folder items through the import path (60 %
photos, 25 % videos, 15 % text, with photo/video facts; sources from `make_s2_media.sh stress/`), then
flings (3 down, 2 up) and drags (8 slow) All, Videos, Photos and a 4,000-item folder, recording every
`FrameTiming`, RSS and the HOM-04 cache, and leaves the library as found. The first attempt (09:26)
failed to load (`vm_service` "client closed with pending request", a tool flake); the re-run
10:32–10:34 passed:

| Tab | fling: frames, build p90 / p99, build+raster > 8 ms, spans > 2 frames | drag: same | thumb LRU peak (cap 64 MB), evictions, generated / disk hits |
|---|---|---|---|
| All | 651, 7.8 / 18.0 ms, 84, 7 | 582, 3.9 / 6.7 ms, 10, 0 | 34.5 MB, 0, 208 / 0 |
| Videos | 658, 6.6 / 10.3 ms, 58, 0 | 576, 2.0 / 7.9 ms, 17, 0 | 64.0 MB, 385, 232 / 43 |
| Photos | 655, 5.5 / 12.2 ms, 28, 7 | 582, 2.3 / 4.8 ms, 2, 1 | 64.0 MB, 490, 344 / 133 |
| Folders (big folder) | 654, 5.4 / 8.7 ms, 22, 1 | 589, 4.1 / 6.7 ms, 9, 0 | 64.0 MB, 62, 247 / 0 |

Seeding 5,000 entries took 7.5 s; Home with tabs 702 ms after the pump; first frame after a tab tap
478–708 ms; RSS max 430 MB, back to 154–182 MB after each tab; no thumbnail failures, no exception.
The LRU never exceeds its 64 MB cap. The simulator runs a **debug (JIT)** build only (no profile mode
on the iOS Simulator), so the frame numbers are indications, not the ARCH §10.1 verdict, which is
HOM-14 / QA-104 on the device lab: deferred: no device available.

Real Save to Photos was also tried (`DV_S2_REAL_PHOTOS=true` after `simctl privacy grant
photos-add`): `flutter test` reinstalls the app, the grant is gone, and iOS shows the add-only prompt,
which a Flutter test can't answer; the run timed out at that prompt (screenshot
`s2-save-to-photos-prompt.png`). The prompt itself shows the 1.1 usage string "Dovo saves the
videos you export to your photo library." (FIX-S2Q-4). The real share sheet, UIDocumentPicker export
and PHPicker need a person: deferred: no device available (manual simulator check for S2-R).

Not driven in E2E, covered by widget tests: Recently deleted expiry (fake clock, §4), the photo
library permission flow ("Show my photo library" would hit D-2), favourites and search UI (HOM-19).

### 3. Full v1.1 suite on the iOS Simulator, flags off and on

`scripts/ci/editor/e2e_ios.sh iphone`, `DV_E2E_IPHONE="iPhone 16"`, `DV_E2E_IPHONE_RUNTIME="iOS 26.5"`,
models read in place from `/Users/besaoct/dovo-models` (nothing downloaded). The script passes the
v1.1 release defines `DOVO_EDITOR=true`, `DOVO_AUTO_CAPTIONS=true`.

| Batch | 1.2.0 defines | Started / ended | Result |
|---|---|---|---|
| 1 · every 1.2.0 flag off | none | 07:25 / 07:58; re-run on `2aafc88` (product code identical at `7d943c3`) 10:35 / 11:03 | **20 of 20 files pass** both times (s01–s18, `x_android_api28`, `x_ios_background_export`; `x_android_export_background` skipped on iOS as designed) |
| 2 · S2 flag set | `DOVO_FILES_HOME=true` (via `DV_E2E_EXTRA_DEFINES`, confirmed on the running `flutter test` command line) | re-run after FIX-S2Q-5: 11:51 / 12:21 | **20 of 20 files pass** (s01–s18, `x_android_api28`, `x_ios_background_export`; `x_android_export_background` skipped on iOS as designed) on the **wired library**: `E2eApp._boot` now adds `filesHomeOverrides` as `lib/main.dart` does (store on its isolate writer, daily sweep, thumbnails, import service). First run 08:14 / 08:42 was partial (no library, FIX-S2Q-5) |

Simulator realities, reported not failed (both batches): HEVC/MOV not offered (`hevcEncode false`);
`pausedInBackground observed: false`; s13 start latency 267 / 233 ms (device budget 100 ms). s07 burned
cues 341 and 324 changed samples; s08 3 cues; s15 head -14.6 dBFS, body -9.0 dBFS. Logs and summary:
`build/e2e/ios/6663101E-6BE7-47D4-B3B8-055700BF2E02/`. In the first run the iPhone 16 simulator was
already booted (not by this ticket) and was left as found; for the re-run S2-Q booted it and shut it
down at 11:03. Batch 2 was re-run 11:51–12:21 once FIX-S2Q-5 landed, in one `e2e_ios.sh iphone`
batch (models staged from `/Users/besaoct/dovo-models`, nothing downloaded); the script booted
the iPhone 16 and shut it down at 12:21. Simulator realities in that batch match batch 1 (HEVC/MOV not
offered, `pausedInBackground observed: false`, s13 start latency 200 ms, s07 341 / 324 changed samples,
s08 3 cues, s15 -14.6 / -9.0 dBFS).

History (superseded by the re-run above): the first batch 2 was **partial**. QA-00's `E2eApp._boot` mirrors
`lib/main.dart` step by step but not S2-W's `filesHomeOverrides`, so in the flag-on batch the Home is
the Files & Media Home **without** a library store: library tabs empty, the Overview's Import hidden,
no import service, no thumbnails. That is not the composition `lib/main.dart` ships in the S2 release
candidate, so "the full v1.1 suite re-run with the slice's flags on" (BUILD_PLAN §0 S<n>-Q) is only
partly met: the run proves the 1.1 flows survive the new Home shell, not that they survive next to
the wired library (store on its isolate writer, daily sweep, thumbnail cache and its memory-pressure
trim, import service). §2 covers the wired library for the S2 flows only. **FIX-S2Q-5 blocks the
S2-Q verdict** until it landed; it is now closed and the row above replaced.

### 4. Persistence (QA-106 scope for S2)

`test/v12/s2_qa/s2_persistence_test.dart` (new, 4 tests, green) opens the library the way the app
does (`filesHomeOverrides` → `LibraryStore.open` with the isolate writer under `libraryRootIn(<support>)`):

- nested folders, a folder's sort, imported files (bytes), favourites, Recents and Recently deleted
  (days left 27 after 3 days) survive a close and reopen; restore after the restart returns to the
  folder; the original is unchanged (bytes and timestamp);
- Recently deleted expiry across restarts with a fake clock: still there after 29 days (1 day left),
  purged by the launch sweep after 31 days (row and files gone);
- a corrupt `library.db` is quarantined at the next start and the library rebuilt from the files
  (same entry id);
- backup classes: `library.db`, `files/` included; `imports/` excluded.

On the simulator the S2 E2E's reopen step passed (§2). Plus HOM-17's own crash, recovery, property and
expiry tests in `dovo_library` (§1). Named sorts live in SharedPreferences
(`PrefsSortPreferenceStore`, HOM-19 tests). iOS device backup / restore and Android device-to-device
transfer of Dovo folders: deferred: no device available.

### 5. Overflow and accessibility (QA-105 scope for S2)

`test/v12/s2_qa/s2_matrix_test.dart` (new, 10 tests, green) boots `DovoApp` with the app router and
the S2 wiring over a HOM-17 fixture library with very long names, nested folders, a trashed file, a
favourite and a recent, and visits: Overview (Import, search, Recent photos, Favourites, Recents),
import sheet, its folder chooser, All, an All row menu, a document's file menu, File info, Videos,
Photos, the Photos selection bar, the photo viewer, its info sheet, Folders root, a nested folder with
breadcrumbs, Recently deleted.

| Check | Sizes | Result |
|---|---|---|
| No exception (overflow) on every surface | 280, 375, 768, 1280 px × text scale 0.85, 1.35 | pass (8 runs) |
| `iOSTapTargetGuideline` (44 pt), `labeledTapTargetGuideline`, `textContrastGuideline` on every surface | 375 px × 1.0, 1280 px × 1.35 | pass (2 runs) |

The per-ticket matrices (HOM-05…HOM-13, HOM-18…HOM-20, HOM-22, HOM-17 Settings) and S2-W's composed
matrix are green inside the §1 counts. Custom components only (rule 31) is enforced by the
architecture test (green except rule 30). VoiceOver pass on the Home tabs and folder operations:
deferred: no device available (simulator VoiceOver not scripted).

### 6. Network guard (QA-103 scope for S2)

- S2 adds **no host**. Static scan of `dovo_library/lib`, `dovo_library_native/lib` and
  `darwin/Classes`, `dovo_features/lib/src/library`, `lib/wiring` for `HttpClient`, `package:http`,
  sockets, `URLSession`, `NSURLConnection`, `Uri.http(s)` and URLs: only Pigeon's generated comment and
  the 1.1 Open link hint.
- PhotoKit requests set `isNetworkAccessAllowed = false` everywhere (PhotoLibraryService, thumbnailer):
  iCloud-only originals are never downloaded (ARCH §9.1).
- HttpOverrides spies: none created in the S2 E2E on the simulator (§2) nor in the matrix flows (§5).
- Rule 21 (no sockets in library/native code) is in the green part of the architecture test.
- Device-level spy (QA-103's `integration_test/v12/network_spy/`): not built yet; deferred to QA-103.

### 7. Android Emulator half

Windows / Android lane, branch `v1.2-android`, 2026-10-22, 21:32–23:25. **Tree: `89b75ad`**
(= `origin/v1.2-wip` `231e06d` merged as `6d87965`, plus an empty report commit; it carries D-3
`e4efa6d`, HOM-02A `74ce560`, HOM-04A `05f3ff5`, HOM-20A `86ea8f6`, HOM-22A `ad425e7`), clean
working tree, version `1.0.0+1` untouched. Host: Windows 11, Flutter 3.44.8 (Dart 3.12.2), JBR
21.0.10. Emulators on `emulator-5554` only, one at a time: **Pixel_9_Pro_XL_API_35** (API 35,
google_apis x86_64) for everything below, **Pixel_API_29** (API 29) for the D-3 `fullBackupContent`
check and a launch check. QA changed no product code and committed no test change. Evidence (not
committed): `build/s2_android/` and `build/e2e/android/emulator-5554/` in the worktree `C:/dev/v12`.

**Gate verdict (Android half): green, with two low QA-tooling FIX requests (FIX-S2Q-A1, A2).** The
full v1.1 suite passes with `DOVO_FILES_HOME=true` on the wired library (17 of 18 + 7 of 7
Android phases; s13 is the owner-accepted emulator-microphone limitation), the S2 E2E passes every
step on Android once its iOS-only "Save to Files" expectation is relaxed locally (the unmodified
file stops at that step, FIX-S2Q-A1), `dovo_library` is green on the Windows host, and the
`bmgr` checks confirm D-3 on API 35 (cloud backup and device transfer) and API 29.

**D-7 check (bundled SQLite on Android): pass** (first round, `742b647`; tree then: S2 candidate
071cfe4 via 09909b0 + D-3 + HOM-02A; debug APK, `DOVO_FILES_HOME=true`, other flags off):

| Check | API 35 (Pixel_9_Pro_XL) | API 29 (Pixel_API_29) |
|---|---|---|
| `libsqlite3.so` in the APK | arm64-v8a, armeabi-v7a, x86_64 (from `sqlite3_flutter_libs`) | same APK |
| `files/library/` after first launch | `library.db` (+ `-wal`, `-shm`), `files/`, `imports/` | same |
| `[files-home] Library unavailable` in logcat | absent | absent |
| Folders tab: Dovo folders | Imported ("kept by Dovo") and Recently deleted shown | same |
| Photos tab (HOM-02A) | "Show my photo library" opens the system dialog (Allow limited access / Allow all / Don't allow); after Allow all a photo pushed to the device appears in the grid live | not run |

The release candidate repeats these on `89b75ad` with the release APK (§Release candidate, Android
candidate).

#### 7.1 S2 packages on the Windows host

| Package / suite | Command | Result |
|---|---|---|
| `dovo_library`, `dovo_search`, core photo tests | `scripts/ci/v12/library.sh` (Git Bash) | **exit 0** (1 min 48 s): analyze clean; `dart test -x benchmark` **292 pass, 3 skip** (two "links need POSIX permissions", one "chmod is POSIX"), `-t benchmark -j 1` 3 pass (HOM-19: 50,000 names, mean 4.09 ms, worst 16 ms per keystroke); search 4, core 14 pass |
| `dovo_library` import tests, flake check | `dart test test/import`, three times | 46 / 46 / 46 pass |
| `import_memory_test.dart` without a Unix `cp` | `dart test` from PowerShell | pass (import 1841 ms, OS copy 720 ms, RSS +4.0 MB): FIX-S1Q-A4 closed by the child-process rewrite |

All six Windows-host failures of `33b3b8d` are gone after `ba9e576` (report commit `89b75ad`), so
FIX-S1Q-A4 and FIX-S1Q-A5 can close. The HOM-02A/04A/20A/22A module tests (JVM, and instrumented on
API 35 / 29 / 28) are recorded in those commits and were not repeated here.

#### 7.2 S2 E2E on the Android Emulator

`integration_test/v12/s2/s2_files_home_test.dart` on API 35, driven by `e2e_host.sh` directly
(`e2e_android.sh` has no extra-define pass-through yet, FIX-S2Q-A2):

```text
integration_test/v12/s2/tool/make_s2_media.sh        # Pillow 12.3.0 + ffmpeg 7.1.1, nothing downloaded
# shared folders as e2e_android.sh's prepare_shared (files/, e2e_handshake, ..., s2_media: 2777), then
adb -s emulator-5554 push build/e2e/s2_media/. /sdcard/Android/data/com.vecvel.dovo/files/s2_media/
MSYS2_ARG_CONV_EXCL="/sdcard;/storage;/data/local;--dart-define=DV_S2_MEDIA" \
  integration_test/editor/tool/e2e_host.sh -p android -d emulator-5554 -D DOVO_FILES_HOME=true \
  -D DV_S2_MEDIA=/sdcard/Android/data/com.vecvel.dovo/files/s2_media \
  run integration_test/v12/s2/s2_files_home_test.dart
```

On Git Bash the `DV_S2_MEDIA` define must be excluded from MSYS path conversion, or the app gets
`C:/Program Files/Git/sdcard/...`. The **unmodified file fails at step 5** (21:43–21:46): after the
selection bar's save action it waits for `SaveOutTarget.files`, but on Android the primary save
target of a photo is `SaveOutTarget.downloads` (`file_out.dart` `primarySaveTarget`; the action ran
and the selection bar closed): FIX-S2Q-A1. With that one expectation widened to `files ||
downloads` in an untracked local copy (deleted after the run), the scenario **passes, 1 of 1**
(21:46–21:48):

| Step | Result |
|---|---|
| Home with the flag: tabs, no Documents; library at `files/library` | pass |
| Nested Dovo folders Trips › Japan | pass |
| Import: photo "From Photos" into Japan, video "From Files" into Imported; copies byte-equal; staged copies removed | pass (86 741 B, 1 643 193 B) |
| Viewer File info with EXIF (Taken, Camera, Lens, Exposure, Dimensions, …) | pass: "21 October 2026, 09:05", "Dovo QA S2 Test Cam", "2400 × 1600 · 3.8 MP" (screenshot `s2-05-photo-info`); exposure as the fixture writes it (N-3) |
| Share from the viewer hands over the library photo (`image/jpeg`) | pass |
| Video plays from All (duration 4021 ms, position advances) | pass |
| Selection bar: save out (Save to Downloads on Android), Save to Photos (both recorded at the file-out port); library file unchanged | pass with the local widening (FIX-S2Q-A1) |
| Delete both, Recently deleted lists them, photo restored to Trips › Japan | pass |
| Library closed and reopened: folders, entries, Recents, Recently deleted persist; video restored; files present; originals unchanged | pass |
| Network: no `HttpClient` created | pass |

Evidence: `build/s2_android/e2e_s2/` (9 screenshots, both test logs). The real Save to Downloads,
share chooser and open-in ran in the release smoke (§Release candidate). The S2 Home stress probe
(§2a) was not run on Android (HOM-14 owns the frame verdict on devices; a debug JIT build on the
emulator adds no verdict).

#### 7.3 Full v1.1 suite on the Android Emulator, `DOVO_FILES_HOME=true`

`DOVO_E2E_MODELS=C:/dev/models DOVO_E2E_FRESH=1 scripts/ci/editor/e2e_android.sh emulator-5554`
(headless, `-no-audio`, API 35), 22:01–23:01, on the wired library (`E2eApp._boot` adds
`filesHomeOverrides`, FIX-S2Q-5). `e2e_android.sh` cannot pass extra defines yet (FIX-S2Q-A2), so a
`flutter` wrapper first on `PATH` (scratch, outside the repo) inserted
`--dart-define=DOVO_FILES_HOME=true` into every `flutter test`; its marker line is in **26 of
26** test logs, next to the script's `DOVO_EDITOR=true DOVO_AUTO_CAPTIONS=true`. The other
1.2.0 flags stayed off (the S2 flag set). The flags-off batch was not repeated on Android (S1-Q
§6.3 ran it on `f865874`).

| Batch | Result |
|---|---|
| s01–s12, s14–s18 | **17 of 18 pass**, no harness retry, no emulator restart |
| s13 | fail: voiceover level in the export -91.0 dBFS (needs > -60): the emulator microphone feeds silence (owner-accepted emulator limitation, as in QA-02 and S1-Q). Start latency 1100 ms (device budget 100 ms) |
| `x_android_export_background` fgs, fgs-check, cancel, swipe, swipe-check, death, death-check | **7 of 7 phases pass** |

Evidence: s07 burned cues 313 / 293 changed samples (needs > 180), HEVC/MOV not offered (`hevcEncode
false`, reported); s08 3 cues from the tiny model; s15 head -15.1 dBFS, body -9.0 dBFS; no "Library
unavailable" line. Summary and logs: `build/e2e/android/emulator-5554/` (`summary.txt`) and
`build/s2_android/v11_suite_flag_run2.log`. A first attempt at 21:49 was discarded: a stopped
driver kept running beside the new one on the same emulator; the numbers above are the clean rerun.

#### 7.4 Persistence and the D-3 backup rules (`bmgr`)

Procedure of `packages/dovo_editor_core/test/store/gc/README.md` (V-A7) with the **release** APK
of §Release candidate, after the smoke had imported a photo, a video and a PDF (1.73 MB in
`files/library/files/`): `adb root`, `bmgr enable true`, transport
`com.android.localtransport/.LocalTransport`, `bmgr backupnow com.vecvel.dovo`, the full-backup
tar pulled and listed. Afterwards the transport parameters were deleted, the GMS transport
re-selected, Backup Manager disabled again (as found) and `adb unroot`.

| Check | Result |
|---|---|
| API 35, cloud backup (LocalTransport default) | `Success`; the tar holds `sp/` (FlutterSharedPreferences, dovo_library_native), `f/fonts`, profile files, `f/dovo` (empty dir); **no `f/library` entry** |
| API 35, device transfer (`backup_local_transport_parameters is_device_transfer=true`) | `Success`; the tar holds **`f/library/library.db` (+ `-wal`, `-shm`) and the three library files** (`s2_doc.pdf` 4 727 B, the video 1 643 193 B, the photo 86 741 B); no `f/library/imports` (it was empty, so that exclusion is shown only statically by the D-3 tests); `f/dovo` empty dir |
| API 29, `fullBackupContent` | `Success` on a freshly launched release install (`library.db`, `files/`, `imports/` present): **no `f/library` entry**; Folders shows Imported and Recently deleted, no "Library unavailable" |
| Library across process and emulator restarts | pass: after two emulator restarts (OBS-S2A-2) the three entries, the delete and the restore were intact |

D-3 is verified on the emulator as answered (a5c4c4d answer 7). A real phone-to-phone transfer and a
`bmgr restore` round trip stay with the device check (deferred: no device available). Listings:
`build/s2_android/bmgr/`.

#### 7.5 Observations (not defects yet)

- **OBS-S2A-1 (HOM-20A / HOM-20, owner decision).** Android's Photo Picker hands out URIs whose
  `OpenableColumns.DISPLAY_NAME` is the media id, so photos imported "From Photos" are named
  `1000000704.jpg`, `1000000705.mp4` in the library (iOS keeps `s2_photo.jpeg`). "From Files" (SAF)
  keeps the real name (`s2_doc.pdf`). The E2E uses the staging picker and cannot see this. Options:
  keep (the picker hides names by design), or name picker imports from the capture date.
- **OBS-S2A-2 (emulator).** With the release APK the API 35 emulator process exited silently twice:
  once as playback of the imported clip started, once right after leaving the player (no emulator
  crash report, no app tombstone; library intact). Booted with `-gpu host`, the rest of the smoke ran
  without a restart. Same family as the 1.1 tablet emulator deaths at media_kit video start and
  OBS-S1A-1; the device smoke (checklist item 6) confirms.
- **OBS-S2A-3 (HOM-10 / HOM-02A, low).** With the photo library shown, the Photos tab's album chips
  include `Dovo` and `Movies` (buckets holding only videos on this emulator) while the grid shows
  only photos. Say if video-only buckets should be hidden there.

#### 7.6 FIX requests from the Android half

| Id | Owner | Defect | Evidence | Fix direction |
|---|---|---|---|---|
| **FIX-S2Q-A1** (low, QA tooling) | S2-Q (`integration_test/v12/s2/s2_files_home_test.dart:407`) | Step 5 waits for `SaveOutTarget.files`, but on Android the selection bar's save action uses the primary target `SaveOutTarget.downloads`; the unmodified scenario times out there ("Timed out after 30 s waiting for Save to Files") although the app did the right thing | §7.2, `build/s2_android/e2e_s2/s2_files_home_test.log` | Expect the platform's primary save target (or `files || downloads`) and report which one; with that change the scenario passes on Android |
| **FIX-S2Q-A2** (low, QA tooling) | QA-00 / INT-101 (`scripts/ci/editor/e2e_android.sh`) | No `DV_E2E_EXTRA_DEFINES` / `--target` pass-through (a5c4c4d answer 3), so the flag-on suite needed a `flutter` wrapper and the S2 scenario needs `e2e_host.sh` by hand plus the shared-folder and media preparation | §7.2, §7.3 | Pass `-D` from `DV_E2E_EXTRA_DEFINES` to `e2e_host.sh` and `extra_phase`, accept `--target <file>`, create and open `s2_media` in `prepare_shared` and push the host media there, exclude the define from MSYS conversion. The Windows lane can do it if the lead hands the file over |

### 8. Defects (FIX tickets, block the gate unless marked low)

| Id | Owner | Defect | Evidence | Fix direction |
|---|---|---|---|---|
| ~~FIX-S2Q-3~~ | HOM-20 (import) with HOM-11 (viewer) | Dovo-folder photos never get their photo facts: nothing writes `entry_meta` on import (`LibraryWriter.setMeta` has no caller; `ImportService` commits without `meta`; no import hook reads EXIF), and HOM-11's File info reads only `EntryMeta` for Dovo photos. So imported photos show no Taken, Camera, Lens, exposure or Dimensions, and the Photos grid groups them by file date with width/height 0. The S2 result "photo grid and viewer with EXIF" (§1A) is not met for imported photos | §2 row "Viewer File info", log line `info rows: [name, size, format, source, imported, added, modified]` for a JPEG with full EXIF | An import hook (or the copier) reads EXIF and dimensions after the copy (ImageIO / `ExifInterface` through the native plugin, or a Dart EXIF reader) and calls `setMeta`; HOM-11 test with a real EXIF JPEG through the import path. **Closed** on the second re-run: `photo_facts.dart` reads the copy's header and the commit writes `entry_meta`; the S2 E2E's File info shows Taken, Camera and Dimensions (§2) |
| ~~FIX-S2Q-2~~ (low) | HOM-17 | `LibraryStore.checkInvariants()` throws with the isolate writer the app uses: its op closure captures `this` (`unavailable`), which holds the `ReceivePort` (`Illegal argument in isolate message: object is unsendable`). Only the in-process writer of the tests can run it, so the app and on-device QA can't check invariants | `s2_persistence_test` first draft; stack `LibraryStore.checkInvariants → _IsolateHost.run` | Copy `unavailable` into a local before building the closure (and add a test with `background: true`). **Closed** on the second re-run: the isolate-writer test passes inside `library.sh` (§1) |
| ~~FIX-S2Q-4~~ (low) | INT-104 (`ios/Runner/Info.plist`) | `NSPhotoLibraryAddUsageDescription` is still the 1.1 text "Dovo saves the videos you export to your photo library.", but S2's Save to Photos saves photos and videos from Dovo folders | Simulator prompt screenshot (§2) | **Fixed** (INT-104-plist, 2026-10-22): now "Dovo saves photos and videos you export or save to your photo library." on iOS, and the same string on macOS, together with D-2's `NSPhotoLibraryUsageDescription`. Store answer unchanged |
| ~~FIX-S2Q-5~~ | QA-00 (`integration_test/editor/support/e2e_app.dart`) | `E2eApp._boot` does not add S2-W's `filesHomeOverrides`, so the v1.1 suite with `DOVO_FILES_HOME=true` runs the new Home without the library (tabs empty, no Import, no import service, no thumbnails): not the shipped S2 composition, so §3 batch 2 is partial. **Blocks the S2-Q verdict** | §3 | Add `...(await filesHomeOverrides(prefs: prefs)).overrides` to the boot (nothing with the flag off), then S2-Q re-runs §3 batch 2. **Closed**: `E2eApp._boot` adds the overrides; batch 2 re-run 20 of 20 on the wired library (§3) |
| ~~FIX-S2Q-6~~ (low) | HOM-20 (`dovo_library/test/import/import_memory_test.dart`) | The "2048 MiB import keeps memory flat" test samples `ProcessInfo.currentRss` of the whole test VM, which `dart test` shares with the suites it runs concurrently; next to `property_test` the RSS grew 76.9 MB (limit 64) and `scripts/ci/v12/library.sh` failed. Passes alone (3/3) and with `-j 1` | §1 re-run | Run the test in its own process (a `@Tags(['rss'])` + separate `dart test -t rss` step in `library.sh`, or spawn the copy in a child process and sample its RSS). **Closed**: the copy runs in `import_memory_child.dart` and its own RSS is sampled; `library.sh` passes whole (283) |
| ~~FIX-S2Q-1~~ | HOM-02 | **Closed** on the re-run: both placeholder lists now hold only Quick Look and Inbox (plus `documentThumbnail`); Dart 22 pass, PhotoLibrary XCTests 26 pass, no `NSSavePanel` hang | §1 | — |
| ~~D-5~~ (from §Wiring) | HOM-04 | **Closed** on the re-run: the HEIC miss test uses XCTest `measure` with no log call; rule 30 green | §1 | — |
| ~~D-2~~ (from §Wiring) | INT-104 | No `NSPhotoLibraryUsageDescription`: "Show my photo library" terminates the app (not exercised in E2E for that reason) | §Wiring | **Fixed** (INT-104-plist): string added on iOS and macOS, macOS photos entitlement added; the Gate exercises "Show my photo library" |

Notes (not defects):

- N-1: `Recents` drops an entry while it is in Recently deleted and shows it again after a restore
  (by design of `LibraryReader.recents()`).
- N-2: the v1.1 root widget tests, INT-101's `flags_off_test.dart` and S1-W's `s1_wiring_test.dart`
  assert the flag-off app and fail when the whole file is built with `DOVO_FILES_HOME=true`; the
  flag-on Home is certified by HOM-15 (401 green with the define), S2-W's wiring test and §2/§5. Making
  those files skip themselves under the define (as S2-W's test does) would let a flag-on CI job run
  `test/` whole. Second re-run: still the same 9 (`flags_off_test.dart` 6, `s1_wiring_test.dart` 3).
- N-3 (QA tooling, S2-Q's own fixture): `make_s2_media.sh` hands Pillow plain tuples for ExposureTime,
  FNumber and FocalLength, which Pillow writes as two SHORTs instead of one RATIONAL; ImageIO then
  shows "1 s · ƒ/18 · 26 mm" for what was meant as 1/120 s, ƒ/1.8. The app shows what the file
  says; a camera writes RATIONALs. The E2E doesn't assert exposure. Next S2-Q touch: write
  `TiffImagePlugin.IFDRational` values and assert the exposure line too.

### Files added by S2-Q

| File | Purpose |
|---|---|
| `integration_test/v12/s2/s2_files_home_test.dart` | S2 E2E scenario (§2) |
| `integration_test/v12/s2/s2_home_stress_test.dart` | S2 Home stress probe (§2a) |
| `integration_test/v12/s2/tool/make_s2_media.sh` | Local test media (Pillow, ffmpeg), incl. the stress sources |
| `test/v12/s2_qa/s2_matrix_test.dart` | Composed overflow / a11y matrix and HttpOverrides guard (§5, §6) |
| `test/v12/s2_qa/s2_persistence_test.dart` | Persistence across restarts (§4) |
| `docs/v1.2/qa/S2-QA.md` | This section |

## Release candidate

Ticket **S2-R**, Mac half, on `v1.2-wip`, 2026-10-22, 12:23–12:40. Build tree: `756bb15` with a clean
working tree for code (only this report was modified; the backup `5a9b645` that followed changed only
this file, so `5a9b645` is code-identical). Nothing was signed, uploaded or changed in the signing
settings; the version files were not touched.

**The S2 candidate commit is `756bb15`** (or the code-identical `5a9b645`), at version **`1.0.0+1`**
already in the tree (`pubspec.yaml` `1.0.0+1`, `app_info.dart` `1.0.0` / `1`): unlike S1, no version
revert is needed before signing. It carries the S2 wiring (`filesHomeOverrides`, the library packages,
INT-104's photo strings) and the fixes of the S2-Q rounds. **FIX-S2R-1 is fixed** (2026-10-22: `dovo_library_native` now ships `PrivacyInfo.xcprivacy` declaring file timestamps C617.1, in its own resource bundle; confirmed inside `Runner.app/Frameworks/dovo_library_native.framework/dovo_library_native_privacy.bundle` of a release build). Previously: **It is not uploadable yet: FIX-S2R-1**
(privacy manifest, below) must land first, and fastlane stays blocked by FIX-S1R-1.

### iOS release build

```text
flutter build ipa --release --no-codesign --build-name=1.0.0 --build-number=1 \
  --dart-define=DOVO_EDITOR=true --dart-define=DOVO_AUTO_CAPTIONS=true \
  --dart-define=DOVO_FILES_HOME=true --dart-define=DOVO_PHOTO_EDITOR=false \
  --dart-define=DOVO_BEAUTY=false --dart-define=DOVO_AI_STUDIO=false
```

The v1.1 release defines plus S2's `DOVO_FILES_HOME`; the other 1.2.0 flags off (only S1 + S2 flags
on; S1 adds none). `WhisperCore.xcframework`: `tool/build_ios_xcframework.sh --status` = **up-to-date**
(stamp of 2026-10-16, Xcode 26.6 17F113), used as is; nothing rebuilt or downloaded (cmake is not
installed on this Mac and was not needed).

| Check | Result |
|---|---|
| Build | **pass**, 2 min (archive 101.8 s): `build/ios/archive/Runner.xcarchive` (253.5 MB with dSYMs; S1 247.6 MB); `--no-codesign` skips the IPA export |
| Info.plist (archived `Runner.app`) | `CFBundleShortVersionString 1.0.0`, `CFBundleVersion 1`, `MinimumOSVersion 15.0`, `com.vecvel.dovo`, display name Dovo; `NSPhotoLibraryUsageDescription` present ("Dovo shows your photos and videos in its library and lets you edit them. They stay on your device."), `NSPhotoLibraryAddUsageDescription` the S2 text |
| `check_ios_min_os.sh --min 15.0` on the archived `Runner.app` | **OK**: 28 binaries, 1458 strongly bound symbols probed (S1 1414), weak allowlist BackgroundTasks |
| `nm -um` `NEWLAPACK` on `Runner` and `Frameworks/*` | none |
| Privacy manifests in the bundle | app (`NSPrivacyAccessedAPITypes` empty), Flutter, dovo_whisper, dovo_editor_engine, file_selector, shared_preferences, wakelock_plus, package_info_plus. **None for `dovo_library_native`**, which references `NSURLContentModificationDateKey` (`nm -um`): see FIX-S2R-1 |
| Flutter warning | launch image is the default placeholder (as in 1.1 and S1; owner asset, not a blocker) |

**Size** (unsigned, measured on the archive's `Runner.app`, same method as S1):

| Measure | S1 candidate | S2 candidate | Delta |
|---|---|---|---|
| `Runner.app` on disk | 61.5 MB (62 956 KB) | **63.8 MB (65 324 KB)** | +2.3 MB (+3.8 %) |
| `Payload/Runner.app` zipped (`zip -9`, unsigned stand-in for the IPA) | 24.2 MB (24 237 779 B) | **25.1 MB (25 076 450 B)** | +0.84 MB (+3.5 %) |
| Largest frameworks | App 21.8, Flutter 9.8, Harfbuzz 6.4, editor engine 5.0, whisper 3.5, Avcodec 3.4 MB | App 23.0, Flutter 9.8, Harfbuzz 6.4, editor engine 5.0, whisper 3.5, Avcodec 3.4 MB | App +1.2 MB (S2 Dart) |

S2's native additions: `dovo_library_native.framework` 1.2 MB; `dovo_pdf.framework` (92 KB)
is also linked, reached through `dovo_features` → `dovo_documents` (S3 code with no S2 entry
point). The store file sizes (vs 1.1.0) stay with the owner after upload (ARCH §10.3, AIS-41).

### Install and smoke on the iOS Simulator (iPhone 16, iOS 26.5)

Release and profile builds can't run on a simulator, so the smoke ran a **debug** simulator build of
the same tree, version and defines (`flutter build ios --simulator --debug --build-name=1.0.0
--build-number=1` + the defines above, 69 s), fresh install (app uninstalled, Photos privacy reset),
media from `integration_test/v12/s2/tool/make_s2_media.sh` (`build/e2e/s2_media/`, generated locally,
added to the simulator's Photos with `simctl addmedia`). Driven by hand through the simulator, every
system sheet real (PHPicker, the PhotoKit prompt):

| Step | Result |
|---|---|
| Launch | pass: Home with tabs Home, All, Videos, Photos, Playlists, Folders, Projects; 1.1 quick actions, Import, search, Playlists, Folders; editor and settings buttons. No permission prompt at launch |
| Photos tab asks for access only when opened | pass: opening the tab shows "Show my photo library" (off) and "No photos yet", **no prompt**; turning the row on asks (system sheet with the INT-104 string, Limit / Allow Full / Don't Allow; no crash, D-2 fixed); Allow Full Access lists the system library under "Today". The prompt appeared about 15 s after the tap on the simulator (TCC log shows the request at once; see N-R1) |
| Import a generated photo | pass: Home › Import › From Photos (PHPicker, no library access needed) › the generated JPEG › Imports "s2_photo.jpeg · Imported" into Imported (85 KB) |
| Viewer with File info | pass: Folders › Imported › the photo opens the viewer ("1 of 1"; Share, Favourite, Info, Delete; no Edit, as wired); File info: Name, **Taken 21 October 2026, 09:05, Camera "Dovo QA S2 Test Cam", Lens, Exposure, Dimensions 2400 × 1600 · 3.8 MP**, Size 86.7 KB, Format JPEG, Source "Dovo folder · Imported", Added from Photos, Added, Modified (exposure as the fixture writes it, N-3) |
| Dovo folders | pass: Folders shows Dovo folders (Imported, Recently deleted) and Linked folders (On This Device); breadcrumb Folders › Imported |
| Recently deleted | pass: viewer › Delete › "It stays in Recently deleted for 30 days" › toast "Moved to Recently deleted"; Recently deleted lists it (1 item · 85 KB, 30 days left, Restore / Empty now); Restore → toast, back in Imported. The row shows a generic file icon, not the photo's thumbnail (N-R2) |
| Player still opens | pass: the generated 4 s clip imported From Photos, All › clip opens the player and plays to the end (frame counter 00:00:03.967, 00:03 / 00:04). mpv logs "Could not open/initialize audio device" (simulator, as in 1.1) |
| Editor still opens | pass: player › Edit opens the editor with the clip on the timeline ("Saved", 00:04:00), closes back to the player |
| Settings › Privacy speed-test toggle | pass: "Open network speed tests" off with "You'll be asked the first time it's needed"; on (that sentence goes, answer stored); back off. Library storage follows Privacy (Dovo folders 2 files 1.73 MB, Recently deleted 0 bytes, "included in your device and iCloud backups"); About "Version 1.0.0" |
| Rule 30 | pass: the app's log for the session (2 142 lines) names no imported file; the one path line is iOS's own CoreServices note setting the backup-exclusion attribute |

The simulator was booted for this step and shut down after it.

Device smoke of the signed release build (iPhone 12 mid tier, iPhone 7 iOS 15.8, iPhone 8 iOS 16.7):
deferred: no device available.

### Android candidate

Windows / Android lane, 2026-10-22, 23:02–23:25, on the tree of §7 (`89b75ad`, clean, version
`1.0.0+1` already in the tree: no revert). Nothing was signed, uploaded or changed in the signing
settings; there is no `android/key.properties`. Built alone (no `flutter test` in the tree at the
same time, the S1 lesson).

```text
flutter build appbundle --release --build-name=1.0.0 --build-number=1 \
  --dart-define=DOVO_EDITOR=true --dart-define=DOVO_AUTO_CAPTIONS=true \
  --dart-define=DOVO_FILES_HOME=true --dart-define=DOVO_PHOTO_EDITOR=false \
  --dart-define=DOVO_BEAUTY=false --dart-define=DOVO_AI_STUDIO=false
# then `flutter build apk --release` with the same arguments, for the smoke
```

| Check | Result |
|---|---|
| Build | **pass**: AAB 241 s (warm Gradle), fat APK 40 s; `build/app/outputs/bundle/release/app-release.aab` (copies in `build/s2_android/release/`) |
| Signing | debug key (`CN=Android Debug`), as expected without `key.properties` |
| `check_native_libs.sh` on the AAB | **all checks passed**: 16 KB LOAD alignment of every `.so` incl. `libsqlite3.so`, Whisper libraries exactly `arm64-v8a/libdovo_whisper{,_v82}.so` + `x86_64/libdovo_whisper.so`, 24 `dv_*` exports each, no `libc++_shared.so`, sizes ≤ 3 MB |
| D-7 `libsqlite3.so` | in the AAB for arm64-v8a, armeabi-v7a, x86_64 |
| Version (`aapt2 dump badging` of the APK) | `versionName 1.0.0`, `versionCode 1`, `com.vecvel.dovo`, minSdk 24, targetSdk 36, compileSdk 36; native code arm64-v8a, armeabi-v7a, x86_64 |
| Permissions (D-3, a5c4c4d answers 8, 17) | adds **`READ_MEDIA_IMAGES`** and **`READ_MEDIA_VISUAL_USER_SELECTED`** to the S1 set; no `ACCESS_MEDIA_LOCATION`. `WRITE_EXTERNAL_STORAGE maxSdkVersion=28` is still merged from `dovo_editor_engine`'s plugin manifest (ENG-08; never requested at runtime, HOM-22A question 1) |

**Size** (debug-signed; Play's per-device sizes come from the console after upload, checklist item 14):

| Measure | S1 candidate | S2 candidate | Delta |
|---|---|---|---|
| `app-release.aab` | 95.4 MB (100 061 654 B) | **101.0 MB (105 869 493 B)** | +5.5 MB (+5.8 %) |
| Native libraries per ABI in the AAB (uncompressed) | arm64-v8a 38.8, armeabi-v7a 32.8, x86_64 42.1 MB | arm64-v8a 41.3, armeabi-v7a 35.5, x86_64 44.7 MB | about +2.6 MB per ABI (`libsqlite3.so`, S2 Dart in `libapp.so`) |
| Fat release APK (smoke only) | 120.1 MB | 128.0 MB (134 243 927 B) | +7.9 MB |

**Install and smoke** of the release APK (same tree and defines) on Pixel_9_Pro_XL_API_35, app
uninstalled first; a photo, a clip (from `make_s2_media.sh`) and a 3-page PDF (`spikes/android_pdf/
fixtures/merge_partner_3p.pdf` as `s2_doc.pdf`) pushed to Pictures/, Movies/, Download/ and
media-scanned; `POST_NOTIFICATIONS` pre-granted. Driven with `adb input` + `uiautomator dump`, every
system UI real (permission dialog, Photo Picker, DocumentsUI, share chooser, Print, Drive PDF
viewer). Screenshots `build/s2_android/smoke/r01…r23`.

| Step | Result |
|---|---|
| Launch, Home | pass: tabs Home, All, Videos, Photos, Playlists, Folders, Projects; 1.1 quick actions (Open file / folder / link), Import, Playlists, Folders; editor and settings buttons; no permission prompt at launch |
| Photos tab asks only when opted in | pass: opening the tab shows "Show my photo library" (off) and "No photos yet", **no prompt**; turning it on shows the system dialog (Allow limited access / Allow all / Don't allow); after Allow all the device photo is listed under "Today" **with its thumbnail** (HOM-04A `ms:`) |
| Import "From Photos" (Photo Picker, multi-select) | pass: photo + clip, "Imported" for both into Imported. Names are the picker's media ids (`1000000704.jpg`, `1000000705.mp4`): OBS-S2A-1 |
| Import "From Files" (DocumentsUI) | pass: `s2_doc.pdf` imported with its name |
| Thumbnails | pass: All tab rows show the PDF's page 1, a video frame and the photo |
| Viewer File info | pass: Taken 21 October 2026, 09:05; Camera "Dovo QA S2 Test Cam"; Lens; Exposure (N-3); Dimensions 2400 × 1600 · 3.8 MP; Size 86.7 KB; Format JPEG; Source "Dovo folder · Imported"; Added from Photos |
| Save to Downloads (PDF file menu) | pass: `Download/Dovo/s2_doc.pdf`, SHA-256 equal to the original (`fe76aa8c…`), no storage permission |
| Share (PDF) | pass: system chooser "Sharing 1 file" with Quick Share, Messages, Print, Drive, Bluetooth; Print rendered all 3 pages from the copy in `cache/dovo-out/<UUID>/` (`-r--------`) |
| Open in another app (PDF) | pass: Drive's `PdfViewerActivity` opened the read-only copy (3 pages) |
| Player | pass with OBS-S2A-2: the imported clip opened and played to the end (00:03 / 00:04, replay shown; video surface black under emulator software rendering). The emulator process exited twice around playback; after a restart with `-gpu host` the rest ran clean |
| Delete and restore | pass: viewer › Delete › "It stays in Recently deleted for 30 days"; Folders › Recently deleted "1 item · 85 KB", 30 days left; Restore → back in Imported |
| Dovo folders | pass: Folders shows Dovo folders (Imported "kept by Dovo", Recently deleted) and Linked folders (On This Device) |
| Settings | pass: Library storage after Privacy: "Files you import into Dovo folders aren't in Google's cloud backup. To move them to a new phone, use a phone-to-phone transfer or save them out first."; Dovo folders 1.73 MB, 3 files; Recently deleted 0 bytes; About "Version 1.0.0" |
| Rule 30 | pass: the app's logcat for the session (219 lines) names none of the imported files |
| D-3 backup rules | pass on API 35 and API 29 (§7.4) |

Not done: `bundletool build-apks` from the AAB itself (the APK of the same tree stood in), the
editor round trip in release (covered by the debug suite, §7.3), API 34 / 28 smoke, and the device
smoke of a signed build (owner / lab). The Play Photo and Video Permissions declaration for
`READ_MEDIA_IMAGES` stays with the owner (checklist item 12).

### Release checklist (S2)

| # | Item | Owner | Status |
|---|---|---|---|
| 1 | Gate: S2-W done; S2-Q Mac half green (§Slice QA); Android half of S2-Q | Windows | Android half **green** (§7, `89b75ad`; FIX-S2Q-A1/A2 low, QA tooling) |
| 2 | Version `1.0.0+1` in `pubspec.yaml` and `app_info.dart` (never bumped) | S2-R | **done** (in the tree, no revert needed) |
| 3 | iOS release build with the S1 + S2 flag set, Info.plist, min-OS check, `NEWLAPACK` check, size | S2-R | **done** (above) |
| 4 | Simulator install and smoke | S2-R | **done** (debug build; release impossible on simulator) |
| 5 | **Privacy manifest: FIX-S2R-1** (File timestamp reason for `dovo_library_native`) | HOM-02 (or INT-104) | **open, blocks upload** |
| 6 | Device smoke of the signed build, incl. the first photo prompt and limited access on iOS 15–17 | owner / lab | deferred: no device available |
| 7 | Android release build, native-lib check, emulator smoke | Windows lane | **done** (debug-signed AAB of `89b75ad`, native-lib checks pass, smoke on API 35 green with OBS-S2A-1/2, D-3 `bmgr` on API 35 and 29; see "Android candidate") |
| 8 | **Signing** from a clean checkout of the candidate commit with the exact commands of S1 §Signing step 2 / 3, with `--dart-define=DOVO_FILES_HOME=true` and **without** the `sed` version revert. fastlane lanes still blocked by FIX-S1R-1 (no defines in `flutter_ipa` / `flutter_aab`, build number from `BUILD_NUMBER` or 1) | **owner** (after FIX-S2R-1; fastlane after FIX-S1R-1) | open, blocked |
| 9 | **Upload** to TestFlight / Play internal testing (internal until the owner's go) | **owner** | open |
| 10 | **`legalEffectiveDate`** (still `11 October 2026`) to the release date; regenerate the hosted privacy page **from a build with `DOVO_FILES_HOME=true`** (the S2 text exists only there) | **owner** (date), then the release integration ticket | open |
| 11 | Owner review of the S2 privacy and terms wording (§Wiring "Privacy policy, terms and licences") and Q-S1 (M-Lab wording, from S1) | **owner** | open |
| 12 | **Store answers**: App Privacy unchanged ("Data Not Collected" for S2; M-Lab reading from S1 still open); App Review note for the Photos tab (§Wiring "Store-answer deltas"); Play Data safety unchanged; **Play Photo and Video Permissions declaration** (or Photo Picker only) before the S2 Play upload | **owner** (with legal) | open |
| 13 | Privacy report from the signed archive (Organizer › Generate Privacy Report): **changes from 1.1** once FIX-S2R-1 lands (File timestamp reason added; no data collected) | owner | open |
| 14 | IPA/AAB size vs 1.1.0 from the store reports (S2 unsigned numbers above) | owner, AIS-41 | open |
| 15 | Launch image placeholder (Flutter validation warning) | owner | open, not a blocker |

### Defects (S2-R)

| Id | Owner | Defect | Evidence | Fix direction |
|---|---|---|---|---|
| **FIX-S2R-1** (blocks upload) | HOM-02 (`packages/dovo_library_native/darwin/`), else INT-104 (`ios/Runner/PrivacyInfo.xcprivacy`) | `dovo_library_native` reads file timestamps (`contentModificationDateKey` in `Pickers/PickerCore.swift` and `ExportOut/FileOutCore.swift`, `attributesOfItem` in `PhotoLibrary/PhotoLibraryService.swift` and `PickerCore.swift`), a required-reason API (`NSPrivacyAccessedAPICategoryFileTimestamp`), but neither the plugin (no `PrivacyInfo.xcprivacy`, no `resource_bundles` in its podspec) nor the app's manifest (`NSPrivacyAccessedAPITypes` empty) declares a reason. App Store Connect rejects such uploads (ITMS-91053) | `nm -um …/dovo_library_native` → `_NSURLContentModificationDateKey`; manifest list above | Give the plugin its own `Resources/PrivacyInfo.xcprivacy` (FileTimestamp with `3B52.1` for files the user picked and `C617.1` for files in the app container) and a `resource_bundles` entry, as `dovo_whisper` / `dovo_editor_engine` do; rebuild and re-check the bundle list and the Organizer privacy report (item 13). ARCH §8 (INT-104 platform declarations) already expects the File timestamp and disk space reasons |
| FIX-S1R-1 (from S1) | INT-05 / release integration | fastlane lanes pass no `--dart-define` and default the build number; for S2 they would also need `DOVO_FILES_HOME=true` | `ios/fastlane/Fastfile` `flutter_ipa` unchanged | as in S1 §Defects; S2's flag set adds `DOVO_FILES_HOME=true` |

Notes (not defects; for the device smoke and HOM owners):

- N-R1: on the simulator the PhotoKit prompt appeared about 15 s after "Show my photo library" was
  turned on (the row already read "Your device photos are shown…" meanwhile); the TCC request is issued
  at once, so this looks like simulator latency. Check on a device (item 6).
- N-R2 (low, HOM-18): Recently deleted shows a generic file icon for a deleted photo instead of its
  thumbnail.

**S2-R Mac verdict:** the iOS candidate (`756bb15`, `1.0.0+1`, S1 + S2 flags) builds in release, reads
`1.0.0 (1)` with the 15.0 floor and the photo usage strings, passes the min-OS and `NEWLAPACK` checks,
grows 2.3 MB on disk / 0.84 MB zipped over S1, and smokes green on the iPhone 16 / iOS 26.5 simulator
(debug build of the same tree): Home tabs, the Photos tab asking only after the opt-in, a PHPicker
import with EXIF in File info, Dovo folders, Recently deleted, player, editor and the Privacy
toggle. **It is not ready to upload until FIX-S2R-1 lands** (privacy manifest). Signing, upload, the
effective date, the wording review and the store answers are the owner's; the Android candidate is
done on Windows (`f125f8c`).

## S2 tail (2026-10-23)

Mac answers to the "For you to look at" list of `b8a72cc` (decisions in `ee1c68a`).

- **PDF thumbnail sharpness (HOM-04 / HOM-04A).** `ThumbRequest` carries a render `scale` (screen
  pixels per PDF point); `LibraryThumbnail` sets it to the cell's device pixel ratio for documents
  (media stay at 1), and `ThumbnailService` passes it to `documentThumbnail` as `scale`, the size
  class still bounding the result to `widthPx x heightPx` (a Letter page in L at 3x is drawn at
  1836 x 2376 px and fitted into the 1280 box, about 989 x 1280, instead of 612 x 792 at 1x). The cache key holds the
  scale in hundredths, and a scale other than 1 adds `@<scale>x` to the item's hash directory
  (`l/<hh>/<hash>@3x/<modifiedMs>.thumb`), so 1x and 3x neither collide nor clean each other up;
  scale-1 paths are unchanged, so existing caches stay valid. Tests:
  `test/v12/thumbs/thumbnail_service_test.dart` (the scale reaches the generator, keys and paths
  differ per scale, media ignore it, 2.625 keys as 2.63) and `library_thumbnail_test.dart` (a
  document cell at DPR 3 asks at 3).
- **Apple fetchAlbums parity (HOM-02, Android `5ee89f2`).** `fetchAlbums` now counts each
  collection's photos only (images, not videos) and lists only albums holding photos; video-only and
  empty albums are left out (a page of one still loads by id), as before the hidden album and the
  user library smart album. The filter is the pure `PhotoAlbumListing` in
  `PhotoLibrarySupport.swift`, tested by
  `PhotoLibrarySupportTests.testAlbumsListOnlyThoseHoldingPhotosCountedByPhotos`. The frozen Pigeon
  surface changed only in its doc comment ("System albums and device folders that hold photos,
  counted by their photos (video-only ones are left out)"): the definition and the generated Dart,
  Swift and Kotlin carry the same text, and `pigeon_regeneration_test.dart` (offline, pinned Pigeon)
  confirms the committed output equals a regeneration. No signature changed.
- **S2 E2E on a used install (S2-Q).** `integration_test/v12/s2/s2_files_home_test.dart` now answers
  "Already in Dovo. Keep both or skip?" with Keep both (`import-keep-both-*` key) whenever it shows
  while waiting for an import, and works on what it creates itself: the new top-level folder (the
  writer names it "Trips (2)" when Trips exists), the entries not in the library before the import
  (or their `name (n).ext`), and Recently deleted rows by `trashed-<id>`. A fresh install behaves as
  before; `DOVO_E2E_FRESH=1` is optional. Analyzed clean; not run on a device in this pass.
- **Keyboard focus rings on Android (decision A).** The kit is right: the new
  `packages/dovo_ui_kit/test/focus_ring_android_test.dart` (TargetPlatform.android, the default
  automatic highlight strategy) shows a touch leaves the highlight mode at touch with no ring, a
  mouse hover paints none, a hardware Tab switches the mode to traditional and rings
  `DovoButton`, a second Tab moves the ring to `DovoIconButton`, and the next touch turns it
  off. The app sets no highlight strategy and no root shortcut takes Tab. So Windows' "no in-app ring
  with adb-injected Tab" is recorded as an emulator/tool reality. The likely reason:
  `adb shell input keyevent` injects a virtual-keyboard event (device -1, DOWN and UP back to back)
  that Android's own view-level focus navigation handles (the same path that drew the system frame
  fixed by `2f514ce`), so the framework does not get a Tab key down it acts on and FocusManager stays
  in touch mode. Not verified on a device here; the check, when wanted, is a
  real keyboard (the tablet AVD's `hw.keyboard=yes` host keyboard, or USB/Bluetooth on a device).
  No kit change; no focus effect on touch or hover.
