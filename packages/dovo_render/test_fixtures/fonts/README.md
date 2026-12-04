<!-- OWNER: AIS-13 -->
# Test fonts (AIS-13)

Fonts the render-prep tests (`test/render_prep/rich/`) load with `ui.loadFontFromList`, so script
goldens do not depend on the host's fonts. Every file is licensed under the SIL Open Font License
1.1; its licence travels next to it.

| File | Family registered by the tests | Covers | Source | Licence |
|---|---|---|---|---|
| `NotoNaskhArabic-Regular.ttf` (255,280 bytes, sha256 `6b999662f669b2c9b00c10ce4a110b6f5179c20f3f77e5ccb897e3ab965cf9f5`) | `DvTestArabic` | Arabic (joining, GSUB/GPOS) | Noto Naskh Arabic 1.07 as vendored in the Flutter engine's own text tests (`engine/src/flutter/txt/third_party/fonts`, copied from the local Flutter SDK; no download) | `NotoNaskhArabic-OFL.txt` |

Not vendored yet: Noto Sans Hebrew, Devanagari and Thai and a colour emoji font this package's
Flutter tester can draw (it draws `sbix`, not the engine's `CBDT` Noto Color Emoji). Until AIS-22
brings the Noto families from upstream, the Hebrew, Devanagari, Thai and emoji goldens load the
macOS system fonts at test time (never copied into the repository) and are skipped where those
fonts are missing; see `test/render_prep/rich/support.dart`. Their goldens are therefore Mac
goldens.

Figtree comes from `packages/dovo_ui_kit/fonts` and Playfair Display (a per-run family) from
`catalog/fonts/playfairdisplay`, both OFL.

## `catalog/`

Byte-identical copies of the content fonts the app downloads on demand (`lib/src/fonts/
content_fonts.dart`): `catalog/fonts/<dir>/` for the curated families and `catalog/noto/<dir>/` for
the Noto script families. They are test files only, never app assets: the catalog test checks each
catalog entry's size and SHA-256 against them, and the editor tests register them the way the app
registers a downloaded family. Their OFL texts are the app's licence assets,
`packages/dovo_render/fonts/<dir>/OFL.txt` and `packages/dovo_render/noto/OFL.txt`.
