<div align="center">

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="assets/branding/wordmark/dovo_lockup_stacked.svg">
  <img src="assets/branding/wordmark/dovo_lockup_stacked_light.svg" alt="Dovo" width="240">
</picture>

**One place for media & docs.**

*Play, edit and organise videos, music, photos and documents in one app. A player, a video editor, photo tools and PDF tools, all on your device, with no accounts, ads or tracking.*

[![Flutter](https://img.shields.io/badge/Flutter-3.50-02569B?logo=flutter&logoColor=white)](https://flutter.dev)
[![Engine](https://img.shields.io/badge/Engine-Rust%20%2B%20Swift%20%2B%20Metal-B20710)](#-the-media-engine)
[![On-device AI](https://img.shields.io/badge/Captions-on%20device-FF6F00)](#-video-editor)
[![Platforms](https://img.shields.io/badge/Platforms-iOS%20%7C%20iPadOS%20%7C%20Android%20%7C%20macOS%20%7C%20Windows%20%7C%20Linux-22c55e)](#-platforms)
[![License: Proprietary](https://img.shields.io/badge/License-Proprietary-red.svg)](LICENSE)
[![Sponsor](https://img.shields.io/badge/Sponsor-%E2%9D%A4-ea4aaa?logo=githubsponsors&logoColor=white)](#-sponsor--support)

[At a glance](#-at-a-glance) · [Release](#-release-100) · [Roadmap](#%EF%B8%8F-roadmap) · [Engine](#-the-media-engine) · [Features](#-features) · [Platforms](#-platforms) · [Privacy](#-privacy) · [Build](#-getting-started)

<img src="postdev/app-store/images/appstore-header-3840x1646.png" alt="Dovo: videos, photos and files, in one place" width="100%">

</div>

---

## ✨ At a glance

| | What it does | Status |
|---|---|---|
| 🗂️ **Files & Media Home** | Videos, photos, documents and other files in your own Dovo folders, with tabs, search, sorting, favourites, recents, Recently deleted and ZIP extraction | ✅ **In 1.0** |
| 🎥 **Player** | MKV, MP4, MOV, WebM, AVI, TS and many more, HDR, subtitles, audio tracks, links and streams, Picture in Picture, AirPlay, a 10-band equalizer and A-B repeat, on Dovo's own engine | ✅ **In 1.0** |
| ✂️ **Video editor** | Multi-track timeline, transitions, text, filters, keyframes, masks, green screen, voiceover and music, export up to 4K | ✅ **In 1.0** |
| 💬 **Auto captions** | Captions made on your device, styled, with word timing and karaoke; import and export SRT/VTT | ✅ **In 1.0** |
| 🖼️ **Photo tools** | 17 tools, from Convert and Remove background to Make GIF and Photos to PDF, many on several photos at once | ✅ **In 1.0** |
| 📄 **Documents & PDF** | Read PDFs, text and spreadsheets, preview Office files; organise pages, merge, annotate, sign and compress | ✅ **In 1.0** |
| 📡 **Share on Wi-Fi** | Play a video to people on the same network, in a browser or on another Dovo device, and watch together | ✅ **In 1.0** (iOS) |
| 🧰 **Tools** | Media info, speed test, data usage, Speaker care and storage | ✅ **In 1.0** |
| 🤖 **AI Studio, speakers & search** | Each speaker on their own caption line, search inside photos, scans and videos, and optional bring-your-own-key AI | 🚧 In development |
| 🎨 **Photo editor & beauty** | A full photo editor and a beauty suite for photos and moving video | 🚧 In development |
| 🎵 **Audio** | An Audio tab with songs, albums and artists, a full audio player, lyrics and audio editing | 🗓️ Planned |
| 🖥️ **Desktop editor** and 📷 **Dovo Camera** | The editor on macOS, Windows and Linux; a native camera with document and QR scanning | 🗓️ Planned (1.3) |

**Legend:** ✅ shipped · 🚧 in development · 🗓️ planned

---

## 🚀 Release 1.0.0

Dovo's first store release is **1.0.0** for **iPhone and iPad**. The milestones below (1.1, 1.2, 1.3) are development stages, not store versions: the app version stays `1.0.0+1` until the release.

| Step | State |
|---|---|
| Features for 1.0: Home, player, editor, captions, photo tools, PDF tools, Share on Wi-Fi, tools | ✅ Done, on `main` |
| App Store Connect record: "Dovo: Media, Docs & Editor", subtitle "One place for media & docs", Photo & Video / Productivity | ✅ Created |
| Store text: description, keywords, promotional text, release notes, review notes | ✅ Written (`ios/fastlane/metadata`) |
| Privacy: "Data Not Collected", privacy policy and support page text | ✅ Written; pages go up on the website |
| Store art: iPhone 6.9" and iPad 13" screenshots, header and search images | ✅ Done (`postdev/app-store`) |
| App preview: vertical film, 886x1920, 25 s | ✅ Done |
| Age rating, content rights and App Privacy declarations | ⏳ Owner, in App Store Connect |
| Upload and submit for review | ⏳ After the owner's go |

<p align="center"><img src="postdev/app-store/images/appstore-search-3840x2560.png" alt="Dovo on iPad and iPhone" width="70%"></p>

**Google Play** follows as a later release with every feature on Android (see the roadmap).

---

## 🗺️ Roadmap

### Done

| Milestone | What was built |
|---|---|
| **1.0 Player** | Cross-platform player, library, playlists, queue, Stats for Nerds, speed test, stream check, media info |
| **1.1 Video editor** | Multi-track editor on iPhone, iPad and Android with on-device auto captions ([architecture](docs/v1.1/editor/ARCHITECTURE.md) · [build plan](docs/v1.1/editor/BUILD_PLAN.md)) |
| **1.2 S1–S5** | Foundations and speed test, the Files & Media Home, documents and share-in, PDF tools, rich subtitles ([roadmap](docs/v1.2/V1_2_ROADMAP.md) · [build plan](docs/v1.2/BUILD_PLAN.md) · [Files & Media Home](docs/v1.2/files-media-home/FILES_MEDIA_HOME_PLAN.md)) |
| **1.2 S11** | Share on Wi-Fi: nearby Dovo devices, a browser link or QR code, and Watch together |
| **Native engine on iOS** | Dovo's own readers, decoders, subtitle renderer and streaming; no libmpv or FFmpeg in the iOS app ([plan](docs/v1.2/player/NATIVE_ENGINE.md) · [to-do](docs/v1.2/player/ENGINE_TODO.md)) |
| **Rust core** | The engine's portable core in Rust (`base`, `av`, `ffi`, `image`) with C/NEON kernels, fuzz targets and a test harness |
| **Image engine and photo tools** | Formats, geometry, colour, compositing, animation and a tiled pipeline in Rust, HEIC and subject masks on Apple; the 17 photo tools in the Editor hub |
| **Editor hub** | One Editor tab for video, photo and document editing |
| **Size** | Release build cut from 63.8 MB to about 45 MB (obfuscated Dart, stripped symbols, fonts and models downloaded on first use) |
| **Design** | Cinema theme (black and deep red), Dovo's own icon set, pill tabs, the D+v logo |

### Now

- **1.0.0 on the App Store:** final store art from `main`, then upload and review.
- **S6 AI Studio and speakers:** on-device speaker separation with each speaker on their own caption line, overlapping speech handled, bring-your-own-key AI for clean-up, translation and Ask AI ([AI Studio plan](docs/v1.2/ai-studio/AI_STUDIO_PLAN.md)). Starts with the speaker models on Core ML to keep the app small.
- **S8 Still Photo Mode:** the photo editor: tone, HSL, curves, crop and keystone, masks, text and stickers, presets and batch export ([plan](docs/v1.2/video-editor-update/VIDEO_EDITOR_UPDATE_PLAN.md)).

### Next

| | What |
|---|---|
| **Android with every feature** | The Rust core on Android with a Kotlin layer (MediaCodec, AAudio), the 1.2 features' Android halves, then Google Play |
| **S10 Audio** | An Audio tab (songs, albums, artists from the files' own tags), a full and a mini audio player with lock-screen and AirPlay controls, playlists, lyrics, and audio tools (trim, join, normalise, convert, ringtone, extract audio) |
| **S7 Search** | An on-device index: find a photo by what's in it, a scan by its words, a video by what was said, audio by its tags |
| **S9 Beauty & retouching** | Face tracking and eight beauty categories on photos and moving video |
| **Direct editing of every format** | Edit MKV, WebM, AVI, TS, MXF, ProRes and every other format the engine reads, without converting first |
| **Best-in-class engine** | Recovery for damaged files, more subtitle formats, streaming and every remaining format, each measured on the iPhone |
| **1.3 Desktop editor** | The full editor on macOS, Windows and Linux on the same engine ([plan](docs/v1.3/editor-desktop/DESKTOP_EDITOR_PLAN.md)) |
| **1.3 Dovo Camera** | A native camera with pro controls, live beauty, dual capture, document scanning to searchable PDFs and safe QR and barcode scanning ([plan](docs/v1.3/camera-photo-video/NATIVE_CAMERA_PLAN.md) · [roadmap](docs/v1.3/V1_3_ROADMAP.md)) |

---

## ⚙️ The media engine

Dovo plays and edits with its own engine, `packages/dovo_media_engine`:

- **`core/`** is portable Rust: container readers (Matroska/WebM, MP4/MOV, AVI, MPEG-TS and PS, Ogg, ASF/WMV, FLV, MXF, RealMedia, DV, raw streams, Blu-ray and DVD), audio and video decoders, subtitles and the image engine, behind one C interface (`ffi`). Every reader and decoder is written from its specification and checked bit-exact against conformance streams or the reference decoder, with a fuzz target each.
- **`kernels/`** holds C and NEON hot loops.
- **`apple/`** is the Swift layer: VideoToolbox and AudioToolbox hardware paths, Metal rendering, AirPlay, Picture in Picture, Now Playing, HEIC and subject masks.
- **`android/`** is the Kotlin + JNI layer, in progress.
- **`tool/`** is the harness that runs the core against reference output.

On iOS the app has no libmpv or FFmpeg; dav1d covers AV1 on phones without AV1 hardware until Dovo's own AV1 decoder lands. Android, macOS, Windows and Linux still play through libmpv (`dovo_player_mpv`) and move to the engine format by format.

---

## 📋 Features

<details open>
<summary><b>🗂️ Files & Media Home</b></summary>

- Tabs for Home, Videos, Photos, Documents and folders; Continue watching, recents and favourites on Home.
- Dovo folders: make, rename, move and nest folders and mix any kind of file in them. They live inside Dovo and come along in the phone's backups.
- Import from Photos, Files or another app ("Open with Dovo" and the Share Extension). An import is a copy: originals stay as they are.
- Save to Files or Photos, or share; select many files at once for share, move, delete, merge into PDF or the photo tools.
- Search and sorting by name, date, size or type; Recently deleted keeps removed files for 30 days.
- Open ZIP archives and extract them.

</details>

<details>
<summary><b>🎥 Player</b></summary>

- Plays MKV, MP4, M4V, MOV, WebM, AVI, TS, M2TS, FLV, WMV, OGV, 3GP, MPEG and more, including HDR video and rare audio (DTS, TrueHD, AC-3/E-AC-3, Opus, Vorbis, FLAC, WMA).
- Links and streams: HTTP, HLS, DASH, RTSP, RTMP and more, with a stream check before you play.
- Subtitles from the file or next to it (SRT, ASS/SSA, VTT, PGS and more), drawn by Dovo and lifted above the controls; subtitle and audio delay; audio track switching.
- Picture in Picture, AirPlay, speed 0.25× to 3× with natural pitch, A-B repeat, aspect and zoom, picture adjustments saved per video.
- Volume up to 300% with a limiter, a 10-band equalizer with presets, night mode and loudness levelling.
- Gestures: swipe for brightness, volume and seeking, double-tap to skip (5, 10, 15 or 30 s), control lock.
- Resume where you left off, Video Playlists, the queue with repeat and shuffle, natural sorting and season/episode badges.
- Stats for Nerds: resolution, frame rate, codecs, hardware decoding, dropped frames, A/V sync, bitrate and colour space.

</details>

<details>
<summary><b>✂️ Video editor</b></summary>

- Projects with autosave, crash recovery and undo/redo; your original media is never changed.
- Multi-track timeline with video, audio, text, caption and overlay tracks, thumbnails and waveforms, snapping and markers.
- Trim, split, crop, speed and speed curves, freeze frame, reverse, transitions, text and titles, filters and adjustments, `.cube` LUTs, keyframes, masks, green screen, overlays, voiceover and music.
- **Auto captions** on the device after a one-time speech model download (whisper.cpp): styled captions, word timing, karaoke, a transcript view and timing tools; import and export SRT and VTT, or burn them in.
- Export in any shape, frame rate and resolution up to 4K, H.264 or HEVC, with presets for common sizes and platforms.
- Touch-first on iPhone and iPad, with keyboard shortcuts when a keyboard is attached.

</details>

<details>
<summary><b>🖼️ Photo tools</b></summary>

Convert, Compress, Resize, Rotate, Remove background, Border and frame, Device frame, Combine photos, Contact sheet, Split into tiles, Wallpaper maker, Compare two photos, Colours in photo, Make GIF, GIF to photos, Photos to PDF and PDF to photos.

- Open them from the Editor tab, a photo's ⋯ menu or a selection of photos.
- Many tools work on several photos at once; each saves a new file and leaves the original as it is.
- Save to Dovo, Photos or Files, or share the result.

</details>

<details>
<summary><b>📄 Documents & PDF</b></summary>

- Read PDFs, text files and spreadsheets in Dovo, and preview Word, Excel and PowerPoint files.
- Organise pages (reorder, rotate, delete, split), merge PDFs and photos, annotate, sign and compress, all on the device.
- Saved signatures stay on this device only.

</details>

<details>
<summary><b>📡 Share on Wi-Fi & 🧰 Tools</b></summary>

- **Share on Wi-Fi:** nearby Dovo devices find what you share and play it; anyone else opens a link or QR code in a browser; Watch together keeps everyone in sync.
- **Media info:** the details of any video, audio file, photo or document.
- **Speed test and data usage:** download, upload, ping and jitter, and how much data streaming takes.
- **Speaker care:** clean and test the speakers and microphone.
- **Storage:** what Dovo uses, and clearing caches, history or resume points without touching your files.

</details>

---

## 💻 Platforms

| Platform | Player | Home, documents & PDF | Video editor & captions | Photo tools | Share on Wi-Fi |
|---|---|---|---|---|---|
| **iOS / iPadOS** | ✅ own engine | ✅ | ✅ | ✅ | ✅ |
| **Android** | ✅ libmpv, engine in progress | ✅ (PDF tools partly) | ✅ | 🗓️ | 🗓️ |
| **macOS** | ✅ libmpv | ✅ | 🗓️ 1.3 | 🗓️ | 🗓️ |
| **Windows / Linux** | ✅ libmpv | Home ✅, PDF 🗓️ 1.3 | 🗓️ 1.3 | 🗓️ | 🗓️ |

Order of work: iOS first, then macOS, then Android. Features a device can't support are hidden, not greyed out.

---

## 🔒 Privacy

- **No accounts, analytics, ads or tracking.** The App Store label is "Data Not Collected".
- **Everything runs on the device:** playback, editing, captions, photo tools and PDF tools work offline, and files are never uploaded.
- **Dovo goes online only when you ask:** to play a link, run a speed test, share on Wi-Fi, download a font for titles and captions, or download the speech model for Auto captions (after you agree).
- **AI Studio (in development) is optional and off by default:** requests go only to the provider you pick, with your own key, after you press Send.

---

## ⌨️ Keyboard shortcuts

**Player**

| Shortcut | Action |
|---|---|
| <kbd>Space</kbd> / <kbd>K</kbd> | Play / Pause |
| <kbd>←</kbd> / <kbd>→</kbd> | Seek -5 s / +5 s |
| <kbd>J</kbd> / <kbd>L</kbd> | Seek -10 s / +10 s |
| <kbd>↑</kbd> / <kbd>↓</kbd> | Volume +5% / -5% (up to 300%) |
| <kbd>M</kbd> | Mute |
| <kbd>F</kbd> | Fullscreen |
| <kbd>Esc</kbd> | Close open panels, or leave fullscreen |
| <kbd>T</kbd> | Always on top |
| <kbd>[</kbd> / <kbd>]</kbd> | Speed -0.1× / +0.1× |
| <kbd>I</kbd> | Stats for Nerds |
| <kbd>P</kbd> | Queue |
| <kbd>O</kbd> | Open files |
| <kbd>C</kbd> | Next subtitle track |
| <kbd>#</kbd> | Next audio track |
| <kbd>⌘</kbd>/<kbd>Ctrl</kbd> + <kbd>,</kbd> | Player settings |

**Editor** (iPad and Android tablets with a keyboard)

| Shortcut | Action |
|---|---|
| <kbd>Space</kbd> / <kbd>K</kbd> | Play / Pause |
| <kbd>←</kbd> / <kbd>→</kbd> | Previous / next frame |
| <kbd>S</kbd> / <kbd>⌘</kbd>+<kbd>B</kbd> | Split clip at the playhead |
| <kbd>Delete</kbd> / <kbd>Backspace</kbd> | Delete selected |
| <kbd>⌘</kbd>/<kbd>Ctrl</kbd> + <kbd>Z</kbd> | Undo |
| <kbd>⌘</kbd>/<kbd>Ctrl</kbd> + <kbd>Shift</kbd> + <kbd>Z</kbd> | Redo |
| <kbd>⌘</kbd>/<kbd>Ctrl</kbd> + <kbd>C</kbd> / <kbd>V</kbd> | Copy / paste |
| <kbd>⌘</kbd>/<kbd>Ctrl</kbd> + <kbd>D</kbd> | Duplicate |

---

## 🏗️ Project structure

A Flutter and Dart monorepo with strict package boundaries.

```
dovo/
├── lib/                       App root, composition root, router, wiring
├── packages/
│   ├── dovo_media_engine/     Media engine: Rust core, C/NEON kernels, Swift (Apple) and Kotlin (Android) layers, harness
│   ├── dovo_playback/         Playback controller and the iOS player plugin over the engine
│   ├── dovo_player_mpv/       libmpv player for Android, macOS, Windows and Linux (leaves format by format)
│   ├── dovo_render/           Render and image API: engine contract, reference renderer, fonts, native bridge
│   ├── dovo_video/            Video editor: projects, timeline, preview, panels, export, captions
│   ├── dovo_photo/            Photo viewer and the photo tools
│   ├── dovo_documents/        Document viewers and PDF tools
│   ├── dovo_library/          Files & Media Home: library, imports, native bridges, links, search
│   ├── dovo_features/         Player, Home, Editor hub, settings and tools screens
│   ├── dovo_ai/               AI layer: on-device speech (whisper.cpp), providers, AI Studio
│   ├── dovo_diarization/      On-device speaker separation
│   ├── dovo_data/             Models, storage, natural sort, sessions, SQLite
│   ├── dovo_secure_keys/      Keychain and Keystore for AI keys
│   ├── dovo_platform/         Window, orientation and wakelock bridges
│   ├── dovo_ui_kit/           Design system: Figtree, Dovo icons, components
│   └── dovo_test_support/     Shared test helpers
├── docs/                      Plans: v1.1 editor, v1.2 (Home, AI Studio, engine), v1.3 (desktop, camera)
├── scripts/                   Phone build, release defines, release snapshot, icons, engine benchmarks, CI
└── test/                      App-level tests
```

---

## 🛠️ Getting started

### Prerequisites
- [Flutter SDK](https://docs.flutter.dev/get-started/install) 3.50 (stable)
- [Rust](https://rustup.rs) with the Apple targets (`aarch64-apple-ios`, `aarch64-apple-ios-sim`, `aarch64-apple-darwin`) and, for Android, the Android targets and `cargo-ndk`
- Xcode 26 for iOS and macOS
- Android Studio with the Android SDK, NDK and CMake 3.22.1 for Android
- Visual Studio with C++ build tools for Windows

### Run
```bash
git clone https://github.com/vecvel/dovo.git
cd dovo
flutter pub get
```

Features still in development stay behind `--dart-define` switches (default off). The release build turns on the ones listed in `scripts/release_defines.txt`:

```bash
flutter run -d ios $(grep -v '^#' scripts/release_defines.txt | sed 's/^/--dart-define=/')
```

```bash
flutter run -d macos
```

A release build for a connected iPhone, with symbols kept for crash reports:

```bash
scripts/build_phone.sh
```

### Test
```bash
flutter test
```

```bash
cd packages/dovo_media_engine/core && cargo test --release
```

---

## 💖 Sponsor & support

If Dovo is useful to you, sponsoring helps keep it moving:

- 💖 **GitHub Sponsors:** [github.com/sponsors/vecvel](https://github.com/sponsors/vecvel)
- ☕ **Buy Me a Coffee:** [buymeacoffee.com/vecvel](https://buymeacoffee.com/vecvel)
- 🌐 **GitHub:** [github.com/vecvel](https://github.com/vecvel)
- ✉️ **Support:** support@vecvel.com

---

## 📄 License & conduct

- **License:** Proprietary. Copyright © 2026 Dovo. All rights reserved. See [`LICENSE`](LICENSE).
- **Code of conduct:** see [`CODE_OF_CONDUCT.md`](CODE_OF_CONDUCT.md).
