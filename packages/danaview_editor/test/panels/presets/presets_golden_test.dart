// OWNER: AIS-26
//
// Built-ins apply exactly (AI_STUDIO_PLAN AIS-26): a cue on a track the presets sheet styled with
// each built-in (the same `ApplySubtitlePreset` a tile tap sends) renders through the preview
// overlay with the bundled content fonts (Figtree, Montserrat, Lora, Inter) as the golden shows,
// and the sheet's tile previews (`PresetPreviewPainter`, the same `cueLayoutSpecOf` + API-04
// layout) render the five built-ins side by side. The preview engine's cache holds each tile's
// block (a repaint lays nothing out again).
//
// Regenerate (after reviewing the change) with:
//   flutter test --update-goldens test/panels/presets/presets_golden_test.dart

import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/editor/panels/presets/preset_tile.dart';
import 'package:danaview_editor/src/editor/preview/text_overlay_painter.dart' show TextOverlayScene;
import 'package:danaview_editor/src/editor/state/presets_controller.dart';
import 'package:danaview_editor/src/editor/text/font_catalog.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart';
import 'package:danaview_editor_engine_api/danaview_editor_engine_api.dart' show TextLayoutEngine;
import 'package:danaview_editor_fonts/danaview_editor_fonts.dart' show contentFontsPackage;

import '../../preview/rich_overlay/rich_overlay_support.dart';
import '../karaoke/karaoke_rig.dart' show singWords;

bool _loaded = false;

/// Loads every bundled content family under its package-qualified family (what FontCatalog
/// resolves to).
Future<void> _loadContentFonts() async {
  if (_loaded) return;
  final manifest = await rootBundle.loadStructuredData<List<Object?>>('FontManifest.json', (s) async => json.decode(s) as List<Object?>);
  for (final entry in manifest.cast<Map<String, Object?>>()) {
    final family = entry['family']! as String;
    if (!family.startsWith('packages/$contentFontsPackage/')) continue;
    final loader = FontLoader(family);
    for (final f in (entry['fonts']! as List<Object?>).cast<Map<String, Object?>>()) {
      loader.addFont(rootBundle.load(f['asset']! as String));
    }
    await loader.load();
  }
  _loaded = true;
}

const String _text = 'Sing along now';

(EditProject, CueIds) _styled(SubtitlePreset preset) => cueProject(_text, extra: (ids) => [
      SetCueWords(ids.cue, singWords),
      applyPresetCommand(ids.track, preset),
    ]);

Future<ui.Image> _tiles(TextLayoutEngine engine) async {
  const w = 320.0, h = 180.0, gap = 8.0;
  const n = 5;
  final rec = ui.PictureRecorder();
  final canvas = ui.Canvas(rec);
  for (var i = 0; i < n; i++) {
    canvas
      ..save()
      ..translate(i * (w + gap), 0);
    PresetPreviewPainter(engine: engine, values: BuiltInSubtitlePresets.all[i].values, text: 'Every word counts').paint(canvas, const Size(w, h));
    canvas.restore();
  }
  return rec.endRecording().toImage((n * w + (n - 1) * gap).round(), h.round());
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUpAll(_loadContentFonts);

  late TextLayoutEngine engine;
  setUp(() => engine = FontCatalog.instance.textLayoutEngine());

  for (final preset in BuiltInSubtitlePresets.all) {
    test('golden: a cue styled by ${preset.id}', () async {
      final (project, ids) = _styled(preset);
      final (_, data) = cueOf(project, ids.cue);
      expect(SubtitlePresetValues.of(data), preset.values, reason: 'the track carries exactly the preset values');
      expect(data.presetRef, preset.ref);
      final image = await overlayImage(TextOverlayScene(engine), project, 700000, scale: 0.5);
      await expectLater(image, matchesGoldenFile('goldens/preset_cue_${preset.id.substring('builtin.'.length)}.png'));
      image.dispose();
    });
  }

  test('golden: the built-in tiles; the layout cache serves repaints', () async {
    final image = await _tiles(engine);
    await expectLater(image, matchesGoldenFile('goldens/preset_tiles.png'));
    image.dispose();
    final misses = engine.layouts;
    (await _tiles(engine)).dispose();
    expect(engine.layouts, misses, reason: 'tiles are laid out once (TextLayoutEngine cache)');
  });

  test('each built-in tile paints the caption (ink over the gradient)', () async {
    for (final p in BuiltInSubtitlePresets.all) {
      final rec = ui.PictureRecorder();
      PresetPreviewPainter(engine: engine, values: p.values, text: 'Every word counts').paint(ui.Canvas(rec), const Size(240, 135));
      final image = await rec.endRecording().toImage(240, 135);
      final rgba = await rgbaOf(image);
      image.dispose();
      var bright = 0;
      for (var i = 0; i < rgba.length; i += 4) {
        if (rgba[i] > 200 && rgba[i + 1] > 200 && rgba[i + 2] > 180) bright++;
      }
      expect(bright, greaterThan(40), reason: '${p.id}: white caption glyphs');
    }
  });
}
