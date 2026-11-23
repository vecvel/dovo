# Link videos: resume frames and Save to Dovo (iOS)

Owner decision 2026-11-23 (the recommended options):

- **A. Resume-frame thumbnails.**
- **B. Save to Dovo for direct links**, now. HLS (`.m3u8`) saving is a later step.

iOS only for now. The version stays `1.0.0+1`. No new third-party dependencies.

## LNK-01 · Resume-frame thumbnails (Dart lane)

**Capture.** When playback pauses, the player screen is left, or the app goes to the background
(the `onHide` path), the player saves the frame on screen at that moment:

- **Source:**
  - libmpv: `PlaybackEngine.screenshot(includeSubtitles: false)`.
  - AVPlayer: the plugin's `snapshot`, through the same engine method.
- **File:**
  - Scaled to at most 640 px on its longest side, JPEG at about 80 %.
  - Saved in `<Application Support>/dovo/resume_frames/<sha256 of the media's pathOrUri>.jpg`.
  - Excluded from backups.
  - At most one write in flight per media.
  - Capped at 200 files, oldest first out.
- **When not to capture:**
  - nothing is decoded yet;
  - the video track is off (audio-only background play), so a black frame never overwrites a
    good one;
  - the position is under 2 s.

**Show.** The Continue watching cards, and any other place that shows a recent media item
(Recents rows for local entries keep their library thumbnails), show the resume frame first, when
it exists:

- **Remote links and local files alike:** a link's card shows the frame instead of the globe icon.
- **Otherwise:** the local library thumbnail (local files only), else the placeholder.
- **Refresh:** a fresh capture shows at once, with no stale image cache; key the image by the
  file's modification time.
- **Clean up:** frames go when the item leaves Continue watching (Clear, remove) and with
  "Clear Continue watching".

**Privacy:**
- No network.
- Nothing logged with names, paths or URLs (rule 30).
- The frames folder is cleared by the Storage tool's cache clearing if it lists caches (add it
  there).

**Tests:**
- capture triggers (and the skip cases);
- file naming and the cap;
- the card picks frame > library thumbnail > placeholder;
- a remote card shows its frame;
- cleanup.

## LNK-02 · Save to Dovo for direct link videos (iOS lane, native download + Dart flow)

**Where.**
- **The player's ⋯ sheet:** today it offers "Save to Dovo folder" only for local files
  (`saveableCurrentMedia`).
- **The Continue watching card's ⋯ menu:** for a remote item.

**Which links.** The option appears only for http(s) URLs whose path ends in a video extension the
library imports:

- mp4, m4v, mov, mkv, webm, avi, ts, mpg, mpeg, 3gp, wmv, flv, ogv;
- a query string is fine.

It never appears for HLS (`.m3u8`, a later step), live streams, RTSP/RTMP, or items whose
`MediaRef` carries HTTP headers.

**When the option is hidden (owner 2026-11-23).** The option shows only when saving can actually
work and would add something. It is hidden for:

- **Links that can't be saved:** HLS, live streams, RTSP/RTMP, links with headers, unknown
  extensions, and non-video files.
- **Items already in Dovo:**
  - a link saved before (remember each saved URL with its library entry id; drop the record if
    that entry is deleted);
  - a local file that already is a Dovo library entry (its path under the library root);
  - a file whose content matches an entry (the import's duplicate check, when known).
- **A save already running for this item:** the menu shows "Saving… N %" with Cancel instead.

This applies both in the player's ⋯ sheet and in the card's ⋯ menu. The existing local "Save to
Dovo folder" follows the same rule (today it offers itself for files already in the library and
then says "Already in Dovo folders"). Tests cover each hidden case.

**Native.** Background download on iOS through `URLSessionConfiguration.background`, so it goes on
when the app leaves:

- Progress, completion and failure go back to Dart.
- Cancel is supported.
- Resume data is used when possible.
- A mobile-data check uses `NWPathMonitor` (`isExpensive` / `isConstrained`).

Put it where the architecture rules (`test/architecture/dependency_rules_test.dart`, rules 14, 21)
allow network code. A small new plugin `packages/dovo_downloads` (iOS), registered in those rules
like `dovo_avplayer` (rule H), is the expected shape. Only the app root, or a wiring file, may
import it. Never log URLs (rule 30).

**Flow.**
1. **Size:** a HEAD request first, for the size. Unknown is fine.
2. **Mobile data:** on mobile data (expensive), ask first: "Save on mobile data? About N MB". On
   Wi-Fi, start at once.
3. **Progress:** a toast with "Saving… 42 %", plus a small progress row in the existing import
   sheet if that fits. Cancel is available.
4. **Into the library:** the downloaded file goes through `ImportService` into Imported
   (`ImportSource.file`, `stagedCopy: true`, `sourceHint` player/openWith) with
   `DuplicatePolicy.skip`.
5. **Already saved:** the same URL already saved, or the same content, says "Already in Dovo".
6. **Afterwards:**
   - The Continue watching item is pointed at the saved file, keeping the position (resume
     info), so it plays offline.
   - The resume frame moves with it.
7. **Failures (network, server 4xx/5xx, a full disk):** a clear toast. Partial files are deleted.

**Tests:**
- link eligibility;
- the flow with a fake native port (Wi-Fi, mobile data asked and declined, success, duplicate,
  failure, cancel);
- the repointing keeps the position;
- the architecture rule for the new plugin;
- a native unit or integration check that runs on the simulator against a local HTTP server
  (`python3 -m http.server` serving a generated MP4).

## Gate

- `flutter analyze --fatal-infos` for every touched package and the app.
- Tests: the Home gate (`scripts/ci/v12/home_preservation.sh`), the player and wiring tests, and
  the new packages' tests.
- Build: `flutter build ios --release --no-codesign` with the S1–S5 defines.
- **Simulator smoke on the owner's iPhone 17 Pro.** Serve a generated MP4 locally and open it as a
  link:
  - pause → the Continue watching card shows the frame;
  - ⋯ → Save to Dovo → it downloads into Imported;
  - the card now plays the local file at the same position;
  - an MKV link shows its frame too.
