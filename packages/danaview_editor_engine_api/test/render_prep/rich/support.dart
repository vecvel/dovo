// OWNER: AIS-13
//
// Shared helpers of the rich render-prep tests (AI_STUDIO_PLAN AIS-13): test fonts (Figtree, the
// vendored OFL Arabic font, Playfair Display as a per-run family, macOS system fonts standing in
// for the Noto Hebrew / Devanagari / Thai and emoji fallbacks until AIS-22 vendors them), an engine
// resolving them, karaoke cue builders and pixel helpers.

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor_core/eval.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/plan.dart';
import 'package:danaview_editor_engine_api/danaview_editor_engine_api.dart';

import '../support.dart';

export '../support.dart';

/// Family of the vendored Arabic test font (`test_fixtures/fonts`).
const String arabicFamily = 'DvTestArabic';

/// Family of Playfair Display (a per-run content font).
const String playfairFamily = 'DvTestPlayfair';

/// Host stand-ins for the Noto fallbacks AIS-22 will bundle: family → candidate files.
const Map<String, List<String>> hostScriptFonts = {
  'DvHostHebrew': ['/System/Library/Fonts/SFHebrew.ttf', '/System/Library/Fonts/Supplemental/Raanana.ttc'],
  'DvHostDevanagari': ['/System/Library/Fonts/Kohinoor.ttc', '/System/Library/Fonts/Supplemental/Devanagari Sangam MN.ttc'],
  'DvHostThai': ['/System/Library/Fonts/Supplemental/Ayuthaya.ttf', '/System/Library/Fonts/ThonburiUI.ttc'],
  'DvHostEmoji': ['/System/Library/Fonts/Apple Color Emoji.ttc'],
};

bool _loaded = false;
final Set<String> _hostLoaded = {};

/// Loads Figtree, the Arabic test font, Playfair Display and the available host script fonts once.
Future<void> loadRichFonts() async {
  if (_loaded) return;
  await loadFigtree();
  final arabic = File('test_fixtures/fonts/NotoNaskhArabic-Regular.ttf');
  expect(arabic.existsSync(), isTrue, reason: 'the OFL Arabic test font is vendored');
  await ui.loadFontFromList(arabic.readAsBytesSync(), fontFamily: arabicFamily);
  final playfair = File('../danaview_editor_fonts/fonts/playfairdisplay/PlayfairDisplay-VF.ttf');
  expect(playfair.existsSync(), isTrue, reason: 'Playfair Display is bundled in danaview_editor_fonts');
  await ui.loadFontFromList(playfair.readAsBytesSync(), fontFamily: playfairFamily);
  for (final e in hostScriptFonts.entries) {
    for (final path in e.value) {
      final f = File(path);
      if (!f.existsSync()) continue;
      await ui.loadFontFromList(f.readAsBytesSync(), fontFamily: e.key);
      _hostLoaded.add(e.key);
      break;
    }
  }
  _loaded = true;
}

/// Whether the host stand-in [family] was loaded (else its tests are skipped).
bool hasHostFont(String family) => _hostLoaded.contains(family);

/// Skip reason for a test needing host [family], or null when one of its files exists (usable
/// at test declaration, before [loadRichFonts] runs).
String? hostSkip(String family) => (hostScriptFonts[family] ?? const []).any((p) => File(p).existsSync())
    ? null
    : 'host font $family not available (macOS system font)';

/// Content-font ids of the tests: `figtree` (default), `playfair`.
String testFontResolver(String id) => id == 'playfair' ? playfairFamily : figtreeFamily;

/// The fallback chain injected like AIS-22's catalog list: Arabic, then the host stand-ins.
List<String> testFallbackFamilies() => [arabicFamily, ...hostScriptFonts.keys.where(hasHostFont)];

/// An engine with the test resolver and fallback chain.
TextLayoutEngine richEngine() => TextLayoutEngine(fontResolver: testFontResolver, fallbackFamilies: testFallbackFamilies());

/// A rich spec on a 1920×1080 canvas (block style plus [runs]).
TextLayoutSpec richSpec(
  List<TextRun> runs, {
  double fontSizePx = 48,
  double maxWidthPx = 1400,
  TextAlignH align = TextAlignH.center,
  TextBoxSpec? box,
  TextStrokeSpec? stroke,
  TextShadowSpec? shadow,
  double letterSpacingPx = 0,
  TextDirectionHint direction = TextDirectionHint.auto,
  int color = 0xFFFFFFFF,
  bool bold = false,
}) =>
    TextLayoutSpec(
      runs: runs,
      fontFamily: 'figtree',
      fontSizePx: fontSizePx,
      bold: bold,
      color: color,
      letterSpacingPx: letterSpacingPx,
      lineHeight: 1.2,
      align: align,
      maxWidthPx: maxWidthPx,
      box: box,
      stroke: stroke,
      shadow: shadow,
      direction: direction,
      scale: 1,
      canvasWidth: 1920,
      canvasHeight: 1080,
    );

/// A cue request (base or karaoke highlight) of [spec] at [scale].
SpriteRequest cueRequest(TextLayoutSpec spec,
        {double scale = 1, CueLayoutVariant variant = CueLayoutVariant.base, String id = 'it_cue'}) {
  final reveal = variant == CueLayoutVariant.karaokeHighlight;
  return SpriteRequest(
    key: spriteKeyOf(spec, scale, 1920, 1080, contentFontsVersion, reveal, variant: variant),
    itemId: id,
    source: SpriteSource.cue,
    layoutSpec: spec.toJson(),
    scale: scale,
    canvasWidth: 1920,
    canvasHeight: 1080,
    fontsVersion: contentFontsVersion,
    reveal: reveal,
    variant: variant,
  );
}

/// A karaoke track (progressive, yellow highlight with a glyph background) without a box.
SubtitleTrackData karaokeTrack({CueStyleOverride? highlight, StrokeStyle? outline = const StrokeStyle(widthPt: 3)}) =>
    SubtitleTrackData(
      style: SubtitleStyle(background: null, outline: outline),
      karaoke: KaraokeSettings(
        mode: KaraokeMode.progressive,
        highlight: highlight ?? const CueStyleOverride(color: 0xFFFFD400, highlight: Opt.value(0x99202020)),
      ),
    );

/// A one-second cue with [text].
SubtitleCue cueOf(String text, {List<CueSpan> spans = const [], List<CueWord> words = const []}) =>
    SubtitleCue(id: const ItemId('it_cue'), start: 0, duration: 1000000, text: text, spans: spans, words: words);

/// Decodes premultiplied RGBA into an image (for goldens).
Future<ui.Image> imageOf(Uint8List rgba, int w, int h) {
  final c = Completer<ui.Image>();
  ui.decodeImageFromPixels(rgba, w, h, ui.PixelFormat.rgba8888, c.complete);
  return c.future;
}

/// Paints [layout] like the rasterizer (block centred in a [w]×[h] image at [scale]).
Future<Uint8List> paintCentred(TextBlockLayout layout, int w, int h, double scale, {int? revealCount}) async {
  final rec = ui.PictureRecorder();
  final c = ui.Canvas(rec);
  c
    ..translate(w / 2, h / 2)
    ..scale(scale);
  layout.paint(c, ui.Offset(-layout.blockSize.width / 2, -layout.blockSize.height / 2), revealCount: revealCount);
  final img = await rec.endRecording().toImage(w, h);
  final data = (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!;
  img.dispose();
  return data.buffer.asUint8List();
}

/// Number of pixels in [r] (sprite px) of an RGBA buffer [w] wide matching [test] (r, g, b, a).
int countPixels(Uint8List rgba, int w, ui.Rect r, bool Function(int r, int g, int b, int a) test) {
  var n = 0;
  final h = rgba.length ~/ (4 * w);
  for (var y = r.top.floor().clamp(0, h); y < r.bottom.ceil().clamp(0, h); y++) {
    for (var x = r.left.floor().clamp(0, w); x < r.right.ceil().clamp(0, w); x++) {
      final i = (y * w + x) * 4;
      if (test(rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3])) n++;
    }
  }
  return n;
}

/// The glyph boxes of [layout]'s glyph [index] mapped into a sprite of [w]×[h] at [scale].
ui.Rect glyphRectInSprite(TextBlockLayout layout, int index, int w, int h, double scale) {
  final b = layout.glyphs[index].bounds!;
  final bs = layout.blockSize;
  return ui.Rect.fromLTRB((b.left - bs.width / 2) * scale + w / 2, (b.top - bs.height / 2) * scale + h / 2,
      (b.right - bs.width / 2) * scale + w / 2, (b.bottom - bs.height / 2) * scale + h / 2);
}
