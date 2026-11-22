// OWNER: AIS-16
//
// Helpers of the rich overlay tests (AI_STUDIO_PLAN AIS-16): test fonts (Figtree, the vendored OFL
// Arabic font as the fallback, Playfair Display as a per-run family), an engine resolving them,
// projects with one subtitle cue edited by AIS-05 commands, and the export path's pixels of a cue:
// the AIS-13 sprites (`#c`, and `#k` with its glyph map and the union raster extent for karaoke)
// placed like AIS-14's `lowerCue` (AIS-12 `cueAnchorOf` from the cue's block) with the `#k` texels
// kept by `RenderMath.spriteTexelDrawn` at `karaokeRevealAt`.

import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor_core/eval.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart';
import 'package:danaview_editor_core/plan.dart' show SpriteRequest, SpriteSource, contentFontsVersion, cueSpriteRasterMarginOf, spriteKeyOf;
import 'package:danaview_editor_engine_api/danaview_editor_engine_api.dart';

import '../text_overlay/text_overlay_support.dart';

export '../text_overlay/text_overlay_support.dart';

/// Family of the vendored Arabic test font (engine API `test_fixtures/fonts`).
const String arabicFamily = 'DvTestArabic';

/// Family of Playfair Display (content font id `playfair`).
const String playfairFamily = 'DvTestPlayfair';

bool _rich = false;

/// Loads Figtree, the Arabic fallback and Playfair Display once.
Future<void> loadRichOverlayFonts() async {
  await loadFigtree();
  if (_rich) return;
  final arabic = File('../danaview_editor_engine_api/test_fixtures/fonts/NotoNaskhArabic-Regular.ttf');
  expect(arabic.existsSync(), isTrue, reason: 'the OFL Arabic test font is vendored with the engine API');
  await ui.loadFontFromList(arabic.readAsBytesSync(), fontFamily: arabicFamily);
  final playfair = File('../danaview_editor_fonts/fonts/playfairdisplay/PlayfairDisplay-VF.ttf');
  expect(playfair.existsSync(), isTrue, reason: 'Playfair Display is bundled in danaview_editor_fonts');
  await ui.loadFontFromList(playfair.readAsBytesSync(), fontFamily: playfairFamily);
  _rich = true;
}

/// Content-font ids of the tests: `playfair`, everything else Figtree.
String richFontResolver(String id) => id == 'playfair' ? playfairFamily : figtreeFamily;

/// The engine the overlay and the sprites share in these tests.
TextLayoutEngine richOverlayEngine() => TextLayoutEngine(fontResolver: richFontResolver, fallbackFamilies: const [arabicFamily]);

/// Ids of a [cueProject].
typedef CueIds = ({TrackId track, ItemId cue});

/// A 1920×1080 30 fps project with one caption [text] (0–[duration]) on a subtitle lane, after
/// [extra] commands built from the ids. Further [cues] are added on the same lane first.
(EditProject, CueIds) cueProject(
  String text, {
  TimeUs duration = 4 * us,
  List<EditCommand> Function(CueIds ids) extra = _none,
  List<EditCommand> before = const [],
}) {
  final now = DateTime.utc(2026, 11, 22);
  final empty = EditProject(
    id: const ProjectId('pr_rich'),
    meta: ProjectMeta(name: 'Rich', createdAt: now, updatedAt: now),
    timeline: Timeline(),
  );
  final edit = EditSession(empty, ids: SeededIdGenerator(16));
  for (final c in before) {
    final out = edit.apply(c);
    if (!out.changed) throw StateError('$c -> $out');
  }
  final added = edit.apply(AddCue(0, text, duration: duration));
  if (!added.changed) throw StateError('AddCue: $added');
  final cue = added.affected.single;
  final track = edit.project.index.locate(cue)!.track.id;
  final ids = (track: track, cue: cue);
  for (final c in extra(ids)) {
    final out = edit.apply(c);
    if (!out.changed) throw StateError('$c -> $out');
  }
  return (edit.committedProject, ids);
}

List<EditCommand> _none(CueIds ids) => const [];

/// The cue [id] of [project] and its lane's data.
(SubtitleCue, SubtitleTrackData) cueOf(EditProject project, ItemId id) {
  final loc = project.index.locate(id)!;
  return (loc.item as SubtitleCue, loc.track.subtitle!);
}

SpriteRequest _request(TextLayoutSpec spec, EditProject project, ItemId id, CueLayoutVariant variant) {
  final c = project.settings.canvas;
  final reveal = variant == CueLayoutVariant.karaokeHighlight;
  return SpriteRequest(
    key: spriteKeyOf(spec, 1, c.widthPx, c.heightPx, contentFontsVersion, reveal, variant: variant),
    itemId: id.value,
    source: SpriteSource.cue,
    layoutSpec: spec.toJson(),
    scale: 1,
    canvasWidth: c.widthPx,
    canvasHeight: c.heightPx,
    fontsVersion: contentFontsVersion,
    reveal: reveal,
    variant: variant,
  );
}

/// The export path's pixels of cue [id] at timeline time [t] (file header).
Future<Uint8List> exportLikeCueRgba(TextSpriteRasterizer rasterizer, EditProject project, ItemId id, TimeUs t) async {
  final c = project.settings.canvas;
  final w = c.widthPx;
  final h = c.heightPx;
  final (cue, data) = cueOf(project, id);
  final baseReq = _request(cueLayoutSpecOf(cue, data, c), project, id, CueLayoutVariant.base);
  final karaoke = data.karaoke.isOn;
  final hlReq = karaoke
      ? _request(cueLayoutSpecOf(cue, data, c, variant: CueLayoutVariant.karaokeHighlight), project, id, CueLayoutVariant.karaokeHighlight)
      : null;
  final union = hlReq == null
      ? null
      : TextSpriteRasterizer.unionExtent([rasterizer.rasterExtentOf(baseReq), rasterizer.rasterExtentOf(hlReq)]);
  final base = await rasterizer.rasterize(baseReq, minExtent: union);
  RasterizedSprite? hl;
  Uint8List? hlRgba;
  if (hlReq != null) {
    hl = await rasterizer.rasterize(hlReq, minExtent: union);
    final n = karaokeRevealAt(cue, data, t - cue.start)!;
    hlRgba = Uint8List.fromList(hl.rgba);
    final glyphs = hl.glyphs!;
    for (var i = 0; i < glyphs.length; i++) {
      if (!RenderMath.spriteTexelDrawn(glyphs[i], n)) {
        hlRgba[i * 4] = hlRgba[i * 4 + 1] = hlRgba[i * 4 + 2] = hlRgba[i * 4 + 3] = 0;
      }
    }
  }
  // EXTENDED: AIS-14 (lowerCue places the cue by its block: the sprite minus the raster margin)
  final m2 = 2 * cueSpriteRasterMarginOf(cue, data, c);
  final size = Size2(base.width / base.scale - m2, base.height / base.scale - m2);
  final centre = cueAnchorOf(cue, data, size, c.sizePx).center;
  final rec = ui.PictureRecorder();
  final canvas = ui.Canvas(rec);
  final paint = ui.Paint()..filterQuality = ui.FilterQuality.low;
  Future<void> draw(Uint8List rgba, RasterizedSprite s) async {
    final image = await imageOfRgba(rgba, s.width, s.height);
    canvas
      ..save()
      ..translate(centre.dx - s.width / s.scale / 2, centre.dy - s.height / s.scale / 2)
      ..scale(1 / s.scale)
      ..drawImage(image, ui.Offset.zero, paint)
      ..restore();
  }

  await draw(Uint8List.fromList(base.rgba), base);
  if (hl != null) await draw(hlRgba!, hl);
  final out = await rec.endRecording().toImage(w, h);
  final bytes = await rgbaOf(out);
  out.dispose();
  return bytes;
}

/// An image of premultiplied [rgba] ([w]×[h]).
Future<ui.Image> imageOfRgba(Uint8List rgba, int w, int h) async {
  final buffer = await ui.ImmutableBuffer.fromUint8List(rgba);
  final descriptor = ui.ImageDescriptor.raw(buffer, width: w, height: h, pixelFormat: ui.PixelFormat.rgba8888);
  final codec = await descriptor.instantiateCodec();
  final frame = await codec.getNextFrame();
  codec.dispose();
  descriptor.dispose();
  buffer.dispose();
  return frame.image;
}

/// Asserts that [a] and [b] (RGBA, [w]×[h]) agree within 1 px: ink bounds within 1 px and no
/// blurred-alpha mismatch beyond a 1 px displacement.
void expectWithin1px(Uint8List a, Uint8List b, int w, int h, {String? reason}) {
  final ia = inkBounds(a, w, h);
  final ib = inkBounds(b, w, h);
  expect(ia, isNotNull, reason: 'the overlay paints the cue');
  expect(ib, isNotNull, reason: 'the sprites paint the cue');
  final why = '${reason ?? ''} $ia vs $ib';
  expect((ia!.left - ib!.left).abs(), lessThanOrEqualTo(1), reason: why);
  expect((ia.top - ib.top).abs(), lessThanOrEqualTo(1), reason: why);
  expect((ia.right - ib.right).abs(), lessThanOrEqualTo(1), reason: why);
  expect((ia.bottom - ib.bottom).abs(), lessThanOrEqualTo(1), reason: why);
  expect(mismatchesBeyond1px(a, b, w, h), 0, reason: why);
}
