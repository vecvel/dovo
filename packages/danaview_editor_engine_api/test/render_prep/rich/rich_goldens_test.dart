// OWNER: AIS-13
//
// Sprite goldens of rich runs (AI_STUDIO_PLAN AIS-13) at raster scale 1 and 3 (DPR 1 and 3):
// every style field, mixed runs, a one-word style, per-run outline and shadow, Arabic with letter
// spacing (joining intact), Hebrew, Devanagari conjuncts, Thai, mixed bidi, emoji, and a karaoke
// base / highlight pair. Rendered through TextSpriteRasterizer, the export path the preview
// overlay shares. Hebrew, Devanagari, Thai and emoji use macOS system fonts until AIS-22 vendors
// the Noto families (test_fixtures/fonts/README.md); they are skipped elsewhere.
//
// Update: flutter test --update-goldens test/render_prep/rich/rich_goldens_test.dart

import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor_core/eval.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_engine_api/danaview_editor_engine_api.dart';

import 'support.dart';

const _outline = TextStrokeSpec(color: 0xFF000000, widthPx: 3);
const _shadow = TextShadowSpec(color: 0xFF000000, opacity: 0.7, blurPx: 3, offset: Offset2(0, 3));
const _box = TextBoxSpec(color: 0xFF101828, opacity: 0.75, paddingPx: 10, cornerRadiusPx: 6);

TextLayoutSpec _one(TextRun styled, {String before = 'Style ', String after = ' field'}) =>
    richSpec([TextRun(before), styled, TextRun(after)], fontSizePx: 40, box: _box);

/// Golden cases: name → (spec, host font needed or null).
final Map<String, (TextLayoutSpec Function(), String?)> _cases = {
  'field_family': (() => _one(const TextRun('Playfair', fontFamily: 'playfair')), null),
  'field_size': (() => _one(const TextRun('Large', fontSizePx: 64)), null),
  'field_bold': (() => _one(const TextRun('Bold', bold: true)), null),
  'field_italic': (() => _one(const TextRun('Italic', italic: true)), null),
  'field_color': (() => _one(const TextRun('Colour', color: 0xFFFF5A36)), null),
  'field_underline': (() => _one(const TextRun('Underline', underline: true)), null),
  'field_strike': (() => _one(const TextRun('Strike', strike: true)), null),
  'field_highlight': (() => _one(const TextRun('Highlight', highlight: 0xCCFFD400, color: 0xFF101010)), null),
  'field_outline': (() => _one(const TextRun('Outline', stroke: Opt.value(TextStrokeSpec(color: 0xFFB20710, widthPx: 3)))), null),
  'field_shadow': (
    () => _one(const TextRun('Shadow', shadow: Opt.value(TextShadowSpec(color: 0xFF000000, opacity: 1, blurPx: 4, offset: Offset2(3, 4))))),
    null
  ),
  'mixed_runs': (
    () => richSpec(const [
          TextRun('Mixed ', color: 0xFF7FD7FF),
          TextRun('runs ', fontSizePx: 56, bold: true),
          TextRun('in ', fontFamily: 'playfair', italic: true),
          TextRun('one', underline: true, highlight: 0x99B20710),
          TextRun(' cue that wraps onto a second line ', strike: true),
          TextRun('here', stroke: Opt.off(), shadow: Opt.off()),
        ], fontSizePx: 40, maxWidthPx: 560, stroke: _outline, shadow: _shadow),
    null
  ),
  'one_word': (() => richSpec(const [TextRun('Only '), TextRun('this', bold: true, color: 0xFFFFD400), TextRun(' word is styled')],
      fontSizePx: 40, stroke: _outline), null),
  'per_run_outline_shadow': (
    () => richSpec(const [
          TextRun('Thick', stroke: Opt.value(TextStrokeSpec(color: 0xFF0050FF, widthPx: 6))),
          TextRun(' none ', stroke: Opt.off(), shadow: Opt.off()),
          TextRun('Drop', shadow: Opt.value(TextShadowSpec(color: 0xFFB20710, opacity: 1, blurPx: 0, offset: Offset2(4, 4)))),
          TextRun(' block'),
        ], fontSizePx: 44, stroke: _outline, shadow: _shadow),
    null
  ),
  'arabic_spaced': (
    () => richSpec(const [TextRun('Hi '), TextRun('مرحبا بالعالم', script: TextScriptHint.joining, color: 0xFFFFD400)],
        fontSizePx: 44, letterSpacingPx: 8, stroke: _outline),
    null
  ),
  'mixed_bidi': (() => richSpec(const [TextRun('Say '), TextRun('مرحبا', color: 0xFF7FD7FF), TextRun(' (hello) to 42 friends')],
      fontSizePx: 40, box: _box), null),
  'hebrew': (() => richSpec(const [TextRun('שלום '), TextRun('עולם', bold: true, underline: true)], fontSizePx: 44, stroke: _outline),
      'DvHostHebrew'),
  'devanagari_conjuncts': (() => richSpec(const [TextRun('क्षत्रिय '), TextRun('स्त्री', color: 0xFFFFD400), TextRun(' द्वार')],
      fontSizePx: 44, stroke: _outline), 'DvHostDevanagari'),
  'thai': (() => richSpec(const [TextRun('สวัสดี'), TextRun('ครับ', highlight: 0x99B20710)], fontSizePx: 44, stroke: _outline),
      'DvHostThai'),
  'emoji': (() => richSpec(const [TextRun('Party '), TextRun('🎉👍🏽', fontSizePx: 52), TextRun(' time')], fontSizePx: 40, stroke: _outline),
      'DvHostEmoji'),
  'karaoke_base': (() => cueLayoutSpecOf(cueOf('Sing every word'), karaokeTrack(), const CanvasSpec()), null),
  'karaoke_highlight': (
    () => cueLayoutSpecOf(cueOf('Sing every word'), karaokeTrack(), const CanvasSpec(), variant: CueLayoutVariant.karaokeHighlight),
    null
  ),
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadRichFonts);

  for (final e in _cases.entries) {
    for (final dpr in [1.0, 3.0]) {
      final (build, host) = e.value;
      test('${e.key} @${dpr.toInt()}x', () async {
        final r = TextSpriteRasterizer(engine: richEngine());
        final sprite = await r.rasterize(cueRequest(build(), scale: dpr));
        final image = await imageOf(sprite.rgba, sprite.width, sprite.height);
        await expectLater(image, matchesGoldenFile('goldens/${e.key}@${dpr.toInt()}x.png'));
        image.dispose();
      }, skip: host == null ? null : hostSkip(host));
    }
  }
}
