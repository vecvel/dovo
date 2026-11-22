# Bundled Noto fonts

The Noto script families of the video editor's content fonts (D-60, AIS-22). They make Arabic,
Hebrew, Indic and Thai captions look the same on every device: FontCatalog v2 puts them in the
fallback chain of every text layout (preview, handles and export sprites), ahead of the system
fallback. They can also be picked as fonts by their ids (`noto-sans-arabic`, …).

- Licence: SIL Open Font License 1.1. Each family directory in `noto/` holds the Noto project's
  OFL text as `OFL.txt` (upstream `fonts/LICENSE`, line endings normalised to LF).
- Files: the static, unhinted Regular and Bold TTF of each family. Flutter does not use TrueType
  hinting on iOS or Android, and the unhinted files are the smaller ones.
- CJK is not bundled: Chinese, Japanese and Korean text uses the system fonts (D-60 option a,
  owner decision Q-A7). There are no downloadable font packs (AIS-27 is not scheduled).
- Greek, Cyrillic and Vietnamese are covered by Inter (bundled in `fonts/inter`), which leads the
  fallback chain.
- The curated style families (Figtree, Inter, …) are recorded in `fonts/SOURCES.json`.

To change the set or the pinned commit, edit `notoManifest` / `_notoRef` in
`tool/fetch_fonts.dart` and run `dart run tool/fetch_fonts.dart` (only missing files are
downloaded; `--offline` regenerates the pubspec section, `lib/src/bundled_fonts.g.dart` and the
table below from the files present).

## Size budget

At most 8 MB added to the compressed iOS and Android download (D-60, ARCH §10.3, V-S11). If a
measurement exceeds it, drop Noto Naskh Arabic first, then Noto Sans Sinhala. Measure with
`packages/danaview_editor/tool/measure_font_budget.dart` (see its header).

Measured 2026-11-22 (AIS-22, V-S11), Flutter 3.50, Xcode 27.2, all 13 families (nothing dropped):

| Measurement | Raw | Compressed | Budget |
|---|---|---|---|
| iOS: `flutter build ipa --release --no-codesign`, `Runner.app` zipped as `Payload/` (zip -9), entries below `danaview_editor_fonts/noto/` | 2,687,118 B (2.56 MB) | 1,187,176 B (1.13 MB) | 8 MB: within |
| Estimate: deflate level 6 of `noto/` (tool default and `--app` on the built `Runner.app`) | 2,687,118 B | 1,201,855 B (1.15 MB) | 8 MB: within |
| Android: AAB delta | – | not measured here (Windows lane) | 8 MB |

The font and asset manifests grow by a few hundred bytes on top (13 families, 13 licence assets).
No drop was needed.

## Files

<!-- BEGIN GENERATED (tool/fetch_fonts.dart) -->

Upstream: https://github.com/notofonts/notofonts.github.io (the Noto project, OFL-1.1)  
Upstream commit: `c6f674cf56243b4c0b650134a9020e047eab702e`  
Files: 39, 2687118 bytes (uncompressed)

| File | Upstream path | Font version | Bytes | SHA-256 |
|---|---|---|---|---|
| `noto/notosansarabic/NotoSansArabic-Bold.ttf` | `fonts/NotoSansArabic/unhinted/ttf/NotoSansArabic-Bold.ttf` | Version 2.013 | 141852 | `f4cb79f842a07d1bcf597879574358fb7010f73761396d1d0f2445dfedb4d2ca` |
| `noto/notosansarabic/NotoSansArabic-Regular.ttf` | `fonts/NotoSansArabic/unhinted/ttf/NotoSansArabic-Regular.ttf` | Version 2.013 | 142140 | `bd86ca02f087d7f3c3788ba458fb6b73744c7639ed276b8d870dba6def6c40d0` |
| `noto/notosansarabic/OFL.txt` | `fonts/LICENSE` |  | 4374 | `f2095b08bed08b23a6fe26112fcd679a2bee3f002eef077eb05d215ed1051bd8` |
| `noto/notonaskharabic/NotoNaskhArabic-Bold.ttf` | `fonts/NotoNaskhArabic/unhinted/ttf/NotoNaskhArabic-Bold.ttf` | Version 2.021 | 158172 | `380ac34b249d336e1a43c21053df440594e1e3db8f75fabd4d85b649ca1ea4c6` |
| `noto/notonaskharabic/NotoNaskhArabic-Regular.ttf` | `fonts/NotoNaskhArabic/unhinted/ttf/NotoNaskhArabic-Regular.ttf` | Version 2.021 | 158580 | `c34fdbd98af4dbc45ca192a23d2eeb77032add83086f5fe32957d23b3f36b221` |
| `noto/notonaskharabic/OFL.txt` | `fonts/LICENSE` |  | 4374 | `f2095b08bed08b23a6fe26112fcd679a2bee3f002eef077eb05d215ed1051bd8` |
| `noto/notosanshebrew/NotoSansHebrew-Bold.ttf` | `fonts/NotoSansHebrew/unhinted/ttf/NotoSansHebrew-Bold.ttf` | Version 3.001 | 16900 | `dfdb3056de1f4542b888c77a1a8a750548a802e271479f56e52152423b64dde8` |
| `noto/notosanshebrew/NotoSansHebrew-Regular.ttf` | `fonts/NotoSansHebrew/unhinted/ttf/NotoSansHebrew-Regular.ttf` | Version 3.001 | 16836 | `04272f5600d0ec816d31d0df73b23aa8d3501ea359ebe820da31c11ffcf00853` |
| `noto/notosanshebrew/OFL.txt` | `fonts/LICENSE` |  | 4374 | `f2095b08bed08b23a6fe26112fcd679a2bee3f002eef077eb05d215ed1051bd8` |
| `noto/notosansdevanagari/NotoSansDevanagari-Bold.ttf` | `fonts/NotoSansDevanagari/unhinted/ttf/NotoSansDevanagari-Bold.ttf` | Version 2.007 | 183412 | `ff2f76a23aad41e0608c2d7dbc4bacd247ff3bec78f0ec2a8fb106b561636e58` |
| `noto/notosansdevanagari/NotoSansDevanagari-Regular.ttf` | `fonts/NotoSansDevanagari/unhinted/ttf/NotoSansDevanagari-Regular.ttf` | Version 2.007 | 184228 | `9c7d935139ea6a1e6ad9dbac4f6d27ece1e04bca8123c8888d00a0f9df4724cd` |
| `noto/notosansdevanagari/OFL.txt` | `fonts/LICENSE` |  | 4374 | `f2095b08bed08b23a6fe26112fcd679a2bee3f002eef077eb05d215ed1051bd8` |
| `noto/notosansbengali/NotoSansBengali-Bold.ttf` | `fonts/NotoSansBengali/unhinted/ttf/NotoSansBengali-Bold.ttf` | Version 3.011 | 102440 | `2fe8d779e0f19576d1fc11e39f9154b4326a17b693215017dd1f5a8898c3f2c3` |
| `noto/notosansbengali/NotoSansBengali-Regular.ttf` | `fonts/NotoSansBengali/unhinted/ttf/NotoSansBengali-Regular.ttf` | Version 3.011 | 103704 | `5dceda02816fece18ea6796f474f5d3170f1d862f21b1e809cdc94b1caa4b6ec` |
| `noto/notosansbengali/OFL.txt` | `fonts/LICENSE` |  | 4374 | `f2095b08bed08b23a6fe26112fcd679a2bee3f002eef077eb05d215ed1051bd8` |
| `noto/notosansgurmukhi/NotoSansGurmukhi-Bold.ttf` | `fonts/NotoSansGurmukhi/unhinted/ttf/NotoSansGurmukhi-Bold.ttf` | Version 2.004 | 35712 | `d16804da302ecb2a7defe0502e65136870445fd88f9fddaef60b68d5f1ee7386` |
| `noto/notosansgurmukhi/NotoSansGurmukhi-Regular.ttf` | `fonts/NotoSansGurmukhi/unhinted/ttf/NotoSansGurmukhi-Regular.ttf` | Version 2.004 | 35956 | `2454c944fda799d2861f11c03e492c453e33083dd1e8d99bd6baac8de71ad0f0` |
| `noto/notosansgurmukhi/OFL.txt` | `fonts/LICENSE` |  | 4374 | `f2095b08bed08b23a6fe26112fcd679a2bee3f002eef077eb05d215ed1051bd8` |
| `noto/notosansgujarati/NotoSansGujarati-Bold.ttf` | `fonts/NotoSansGujarati/unhinted/ttf/NotoSansGujarati-Bold.ttf` | Version 2.106 | 140812 | `3ce0cf6e1d0bfe2ef5823772eeb2f25da28ec0c2c1d99c0fce529025723e61a1` |
| `noto/notosansgujarati/NotoSansGujarati-Regular.ttf` | `fonts/NotoSansGujarati/unhinted/ttf/NotoSansGujarati-Regular.ttf` | Version 2.106 | 142760 | `18727143b8eadade0a59dca80959ef784bf8d55e07285d1b4096594dbf829f0a` |
| `noto/notosansgujarati/OFL.txt` | `fonts/LICENSE` |  | 4374 | `f2095b08bed08b23a6fe26112fcd679a2bee3f002eef077eb05d215ed1051bd8` |
| `noto/notosanstamil/NotoSansTamil-Bold.ttf` | `fonts/NotoSansTamil/unhinted/ttf/NotoSansTamil-Bold.ttf` | Version 2.004 | 46428 | `04a472e49fa83b387976756554fe179de631a950d79f652ebba14a39a44f5d71` |
| `noto/notosanstamil/NotoSansTamil-Regular.ttf` | `fonts/NotoSansTamil/unhinted/ttf/NotoSansTamil-Regular.ttf` | Version 2.004 | 46600 | `6634d9cc97a726e670df41281dd32b167a6b9b71f2036e19671ff08fdde0c292` |
| `noto/notosanstamil/OFL.txt` | `fonts/LICENSE` |  | 4374 | `f2095b08bed08b23a6fe26112fcd679a2bee3f002eef077eb05d215ed1051bd8` |
| `noto/notosanstelugu/NotoSansTelugu-Bold.ttf` | `fonts/NotoSansTelugu/unhinted/ttf/NotoSansTelugu-Bold.ttf` | Version 2.005 | 165564 | `44393b05a863057cc2cbfe86623fc20b906b00cf19a2ae9304cdd0f3608889db` |
| `noto/notosanstelugu/NotoSansTelugu-Regular.ttf` | `fonts/NotoSansTelugu/unhinted/ttf/NotoSansTelugu-Regular.ttf` | Version 2.005 | 165212 | `dcb86a5da09365a2d73d725e429403dca988e6d50c1b1d564579a25dbc18bd29` |
| `noto/notosanstelugu/OFL.txt` | `fonts/LICENSE` |  | 4374 | `f2095b08bed08b23a6fe26112fcd679a2bee3f002eef077eb05d215ed1051bd8` |
| `noto/notosanskannada/NotoSansKannada-Bold.ttf` | `fonts/NotoSansKannada/unhinted/ttf/NotoSansKannada-Bold.ttf` | Version 2.006 | 133868 | `e989c72f6fec5a0b3366af5f90e3ce8b2b8a350fc5286c6374f0353937e513f5` |
| `noto/notosanskannada/NotoSansKannada-Regular.ttf` | `fonts/NotoSansKannada/unhinted/ttf/NotoSansKannada-Regular.ttf` | Version 2.006 | 135488 | `2870274619c2a4abe5d6b11fcb7c4a372eba765b6b7881d459b0eb0a609a68eb` |
| `noto/notosanskannada/OFL.txt` | `fonts/LICENSE` |  | 4374 | `f2095b08bed08b23a6fe26112fcd679a2bee3f002eef077eb05d215ed1051bd8` |
| `noto/notosansmalayalam/NotoSansMalayalam-Bold.ttf` | `fonts/NotoSansMalayalam/unhinted/ttf/NotoSansMalayalam-Bold.ttf` | Version 2.104 | 75916 | `165d635d82b0eb0a04275b92b9334c1ece679b99f263727c24c7c92ebcab51e9` |
| `noto/notosansmalayalam/NotoSansMalayalam-Regular.ttf` | `fonts/NotoSansMalayalam/unhinted/ttf/NotoSansMalayalam-Regular.ttf` | Version 2.104 | 77312 | `cc39bb1f7d63b582a2aec1abf2469a43b805a3523a27e0a0eee8cd32702541d5` |
| `noto/notosansmalayalam/OFL.txt` | `fonts/LICENSE` |  | 4374 | `f2095b08bed08b23a6fe26112fcd679a2bee3f002eef077eb05d215ed1051bd8` |
| `noto/notosanssinhala/NotoSansSinhala-Bold.ttf` | `fonts/NotoSansSinhala/unhinted/ttf/NotoSansSinhala-Bold.ttf` | Version 3.000 | 88508 | `438ce1325e788ec0501042dd6e798c0ec02231a42dbf42e72d17b338aa46742a` |
| `noto/notosanssinhala/NotoSansSinhala-Regular.ttf` | `fonts/NotoSansSinhala/unhinted/ttf/NotoSansSinhala-Regular.ttf` | Version 3.000 | 90296 | `46d5b54952a624e6e3981e0968aecc5464f3b1081131dd7a1fcd42fbf7966471` |
| `noto/notosanssinhala/OFL.txt` | `fonts/LICENSE` |  | 4374 | `f2095b08bed08b23a6fe26112fcd679a2bee3f002eef077eb05d215ed1051bd8` |
| `noto/notosansthai/NotoSansThai-Bold.ttf` | `fonts/NotoSansThai/unhinted/ttf/NotoSansThai-Bold.ttf` | Version 2.002 | 20600 | `5227602d7f9108252cfb7d75d6f7b2a26bdb2fc2fa89a702f9063758fb2f86c7` |
| `noto/notosansthai/NotoSansThai-Regular.ttf` | `fonts/NotoSansThai/unhinted/ttf/NotoSansThai-Regular.ttf` | Version 2.002 | 20960 | `d4303fe9c63ebb72759ca8b6d2040c8ae81689f7d08d7b91c656154382b49313` |
| `noto/notosansthai/OFL.txt` | `fonts/LICENSE` |  | 4374 | `f2095b08bed08b23a6fe26112fcd679a2bee3f002eef077eb05d215ed1051bd8` |

<!-- END GENERATED -->
