// OWNER: AIS-13
//
// Shared `.vsprite` fixtures of rich text and karaoke (test_fixtures/sprites/rich/, AIS-13): a
// rich-run sprite and a karaoke base / highlight pair written by the sprite pre-pass (union
// extent, glyph map on the highlight only), for the native decode suites like API-04's
// fixtures. The check runs always; regeneration only with
//   DANAVIEW_REGEN_SPRITE_FIXTURES=1 flutter test test/render_prep/rich/rich_fixtures_test.dart

import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor_core/eval.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_engine_api/danaview_editor_engine_api.dart';

import '../sprite_fixtures_test.dart' show describe;
import 'support.dart';

const String _dir = 'test_fixtures/sprites/rich';

void main() {
  final regen = Platform.environment['DANAVIEW_REGEN_SPRITE_FIXTURES'] == '1';

  test('regenerate test_fixtures/sprites/rich', () async {
    await loadRichFonts();
    final dir = Directory(_dir)..createSync(recursive: true);
    final tmp = Directory.systemTemp.createTempSync('dv_ais13_fx_');
    try {
      final engine = TextLayoutEngine(fontResolver: testFontResolver, fallbackFamilies: const [arabicFamily]);
      final rich = cueRequest(
          richSpec(const [
            TextRun('Rich ', color: 0xFF7FD7FF),
            TextRun('runs', bold: true, underline: true, highlight: 0x99B20710),
            TextRun(' مرحبا', stroke: Opt.value(TextStrokeSpec(color: 0xFF0050FF, widthPx: 4))),
          ], fontSizePx: 48, stroke: const TextStrokeSpec(color: 0xFF000000, widthPx: 2)),
          id: 'it_rich');
      final track = karaokeTrack();
      final cue = cueOf('Sing مرحبا');
      final base = cueRequest(cueLayoutSpecOf(cue, track, const CanvasSpec()), scale: 1.5);
      final hl = cueRequest(cueLayoutSpecOf(cue, track, const CanvasSpec(), variant: CueLayoutVariant.karaokeHighlight),
          scale: 1.5, variant: CueLayoutVariant.karaokeHighlight);
      final m = await SpritePrepass(rasterizer: TextSpriteRasterizer(engine: engine)).run([rich, base, hl], cacheDir: tmp.path);
      final entries = <Map<String, Object?>>[];
      void copy(String name, String key, String note) {
        final bytes = File(Uri.parse(m[key]!.uri).toFilePath()).readAsBytesSync();
        File('${dir.path}/$name').writeAsBytesSync(bytes);
        entries.add(describe(name, VspriteCodec.decodeSync(bytes), note));
      }

      copy('rich_runs.vsprite', rich.key,
          'Figtree 48 px: colour run, bold + underline + glyph highlight run, Arabic run with its own outline; block outline; scale 1');
      copy('karaoke_base.vsprite', base.key, 'karaoke cue "Sing مرحبا" base sprite (#c), no glyph map; scale 1.5');
      copy('karaoke_highlight.vsprite', hl.key,
          'the same cue\'s highlight sprite (#k): same size, scale and origin as karaoke_base, glyph map in logical order; scale 1.5');
      File('${dir.path}/sprites.json').writeAsStringSync('${const JsonEncoder.withIndent('  ').convert({
            'format': 'vsprite',
            'version': 1,
            'spec': 'Same format and manifest fields as ../sprites.json (API-04). karaoke_base and karaoke_highlight '
                'share width, height and scale (D-68 union raster extent).',
            'sprites': entries,
          })}\n');
    } finally {
      tmp.deleteSync(recursive: true);
    }
  }, skip: regen ? false : 'set DANAVIEW_REGEN_SPRITE_FIXTURES=1 to regenerate the shared fixtures');

  test('rich fixtures decode to their manifest; the karaoke pair is aligned', () {
    final manifest = jsonDecode(File('$_dir/sprites.json').readAsStringSync()) as Map<String, Object?>;
    final sprites = (manifest['sprites']! as List<Object?>).cast<Map<String, Object?>>();
    expect(sprites.map((s) => s['file']), ['rich_runs.vsprite', 'karaoke_base.vsprite', 'karaoke_highlight.vsprite']);
    final decoded = <String, VspriteImage>{};
    for (final s in sprites) {
      final img = VspriteCodec.decodeSync(File('$_dir/${s['file']}').readAsBytesSync());
      decoded[s['file']! as String] = img;
      expect(describe(s['file']! as String, img, s['note']! as String), s);
    }
    final b = decoded['karaoke_base.vsprite']!, h = decoded['karaoke_highlight.vsprite']!;
    expect((h.width, h.height, h.scale), (b.width, b.height, b.scale));
    expect(b.hasReveal, isFalse);
    expect(h.hasReveal, isTrue);
  });
}
