<!-- OWNER: AIS-13 -->
# Rich text and karaoke `.vsprite` fixtures (AIS-13)

Same format and `sprites.json` manifest fields as the API-04 fixtures one level up
(`../README.md`); a native decoder passes when every field matches.

| File | What |
|---|---|
| `rich_runs.vsprite` | Figtree 48 px with per-run colour, bold + underline + rounded glyph highlight, an Arabic run (vendored Noto Naskh Arabic test font) with its own outline, block outline; scale 1 |
| `karaoke_base.vsprite` | A karaoke cue's base sprite (`<cueId>#c`), no glyph map; scale 1.5 |
| `karaoke_highlight.vsprite` | The same cue's highlight sprite (`<cueId>#k`): identical width, height and scale (union raster extent, D-68), glyph map in logical cluster order |

Regenerate (only when the format or the generator changes):

```
DANAVIEW_REGEN_SPRITE_FIXTURES=1 flutter test test/render_prep/rich/rich_fixtures_test.dart
```
