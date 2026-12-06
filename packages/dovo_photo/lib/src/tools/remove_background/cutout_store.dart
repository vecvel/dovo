// What Remove background's touch-ups are drawn from, worked out once and kept while the tool is
// open: each photo upright at the size subjects are found at, the things the system found in it
// (cutout_mask.dart), the matte of the things kept with the tool's soft or moved edge, and the
// mask with the brush strokes over it. The preview, the save and the editing layer all read the
// same mask, so what the finger left on screen is what is saved.
//
// Finding things is the slow part (the system's model), so it runs once per photo; a mask is kept
// for each recent state of the edits, so undo and redo don't lay every stroke again.

import 'dart:async';
import 'dart:typed_data';

import 'package:dovo_render/image.dart';
import 'package:meta/meta.dart';

import '../kit/quick_tool_input.dart';
import '../kit/quick_tool_preview.dart' show quickBitmapOf;
import 'background_mattes.dart';
import 'cutout_mask.dart';

/// A photo ready for touch-ups: upright in sRGB at [width] x [height] ([pixels], RGBA) and the
/// things found in it at that size.
@immutable
final class CutoutPhoto {
  /// The photo's copy and its things.
  const CutoutPhoto(this.pixels, this.things);

  /// The photo, upright, at the mattes' size.
  final ImagePixels pixels;

  /// What was found in front of it.
  final CutoutThings things;

  /// The mattes' size.
  int get width => pixels.width;
  int get height => pixels.height;
}

/// The settings a mask depends on besides the strokes: the things kept, the edge's softness and
/// shift (Remove background's sliders), and whether text near the subject is kept with it.
typedef CutoutBase = ({Set<int>? kept, int softness, int refine, bool keepText});

/// The touch-ups' cache (see the file comment).
final class CutoutStore {
  CutoutStore._();

  /// The one store.
  static final CutoutStore shared = CutoutStore._();

  /// The photos kept: the most recent few.
  static const int _photos = 2;

  /// The masks kept: the most recent states of the edits.
  static const int _masks = 8;

  final Map<(String, bool), Future<CutoutPhoto>> _loaded = {};
  final Map<(String, String), Future<Uint8List>> _bases = {};
  final List<({String photo, String base, List<CutoutStroke> strokes, Uint8List mask})> _done = [];

  /// [photo] ready for touch-ups, with the text near its subject kept and each block of text a
  /// thing when [keepText] ([source]: the photo opened, else it is opened and closed here).
  Future<CutoutPhoto> photo(ImageEngine engine, QuickToolInput photo, {required bool keepText, ImageSource? source, ImageTask? task}) {
    final key = (photo.path, keepText);
    final known = _loaded.remove(key);
    if (known != null) return _loaded[key] = known;
    final made = _loaded[key] = _load(engine, photo, keepText, source, task);
    made.then((_) {}, onError: (Object _) {
      if (identical(_loaded[key], made)) _loaded.remove(key);
    });
    while (_loaded.length > _photos) {
      final old = _loaded.keys.first;
      _loaded.remove(old);
      if (_loaded.keys.any((k) => k.$1 == old.$1)) continue;
      _bases.removeWhere((k, _) => k.$1 == old.$1);
      _done.removeWhere((d) => d.photo == old.$1);
    }
    return made;
  }

  static Future<CutoutPhoto> _load(ImageEngine engine, QuickToolInput photo, bool keepText, ImageSource? given, ImageTask? task) async {
    final source = given ?? await engine.open(photo.path);
    try {
      final info = source.info;
      final (w, h) = fitPixels(info.displayWidth, info.displayHeight, subjectMattePixels);
      final pixels = await engine.preview(
        ImageChain.input(ops: [const ImageOrient.upright(), const ImageConvert(ImageColourSpace.srgb), if (w != info.displayWidth) ImageResize(w, h, filter: ImageResizeFilter.area)]),
        [source],
        maxPixels: w * h,
        task: task,
      );
      final mattes = await engine.subjectThings(pixels, keepText: keepText, task: task);
      return CutoutPhoto(pixels, CutoutThings(pixels.width, pixels.height, [for (final m in mattes) _gray(m)]));
    } finally {
      if (given == null) engine.close(source);
    }
  }

  static Uint8List _gray(ImagePixels p) {
    if (p.channels == 1) return p.bytes;
    final out = Uint8List(p.width * p.height);
    for (var i = 0; i < out.length; i++) {
      out[i] = p.bytes[i * p.channels];
    }
    return out;
  }

  /// The matte of the things [base] keeps, with its edge made soft or moved as Remove background's
  /// sliders say (by the engine, as the automatic cut-out's edge is).
  Future<Uint8List> base(ImageEngine engine, QuickToolInput photo, CutoutPhoto p, CutoutBase base, {ImageTask? task}) {
    final key = (photo.path, _baseKey(base));
    final known = _bases[key];
    if (known != null) return known;
    final made = _bases[key] = _base(engine, p, base, task);
    made.then((_) {}, onError: (Object _) {
      if (identical(_bases[key], made)) _bases.remove(key);
    });
    return made;
  }

  static Future<Uint8List> _base(ImageEngine engine, CutoutPhoto p, CutoutBase base, ImageTask? task) async {
    final matte = p.things.matteOf(base.kept);
    if (base.softness == 0 && base.refine == 0) return matte;
    final (w, h) = (p.width, p.height);
    final edge = SubjectEdge.of(w > h ? w : h, softness: base.softness, refine: base.refine);
    final source = await engine.openBytes(quickBitmapOf(ImagePixels(w, h, 1, matte)));
    try {
      final refined = await engine.preview(
        ImageChain.input(ops: [...blurOps(w, h, edge.radius), ImageLut(levelsCube(edge.low, edge.high))]),
        [source],
        maxPixels: w * h,
        task: task,
      );
      if (refined.width != w || refined.height != h) return matte;
      return _gray(refined);
    } finally {
      engine.close(source);
    }
  }

  /// The mask of [photo]: [base]'s matte with [strokes] laid over it.
  Future<Uint8List> mask(ImageEngine engine, QuickToolInput photo, CutoutPhoto p, CutoutBase base, List<CutoutStroke> strokes, {ImageTask? task}) async {
    final matte = await this.base(engine, photo, p, base, task: task);
    return maskOver(photo, base, matte, p.width, p.height, strokes);
  }

  /// [matte] with [strokes] laid over it, from the longest run of them already laid.
  Uint8List maskOver(QuickToolInput photo, CutoutBase base, Uint8List matte, int width, int height, List<CutoutStroke> strokes) {
    final key = _baseKey(base);
    var from = 0;
    Uint8List? start;
    for (final d in _done) {
      if (d.photo != photo.path || d.base != key || d.strokes.length > strokes.length || d.strokes.length < from) continue;
      if (!_prefix(d.strokes, strokes)) continue;
      from = d.strokes.length;
      start = d.mask;
    }
    if (start != null && from == strokes.length) {
      _touch(start);
      return start;
    }
    final mask = cutoutMask(start ?? matte, width, height, strokes.skip(from));
    _done.add((photo: photo.path, base: key, strokes: List.unmodifiable(strokes), mask: mask));
    while (_done.length > _masks) {
      _done.removeAt(0);
    }
    return mask;
  }

  void _touch(Uint8List mask) {
    final i = _done.indexWhere((d) => identical(d.mask, mask));
    if (i >= 0) _done.add(_done.removeAt(i));
  }

  static bool _prefix(List<CutoutStroke> a, List<CutoutStroke> b) {
    for (var i = 0; i < a.length; i++) {
      if (!identical(a[i], b[i])) return false;
    }
    return true;
  }

  static String _baseKey(CutoutBase b) => '${b.kept == null ? 'all' : (b.kept!.toList()..sort()).join(',')}/${b.softness}/${b.refine}/${b.keepText}';

  /// Forgets everything (tests).
  @visibleForTesting
  void clear() {
    _loaded.clear();
    _bases.clear();
    _done.clear();
  }
}
