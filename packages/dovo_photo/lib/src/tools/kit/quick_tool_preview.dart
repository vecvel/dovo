// The live preview of a photo tool: the tool's chain run by ImageEngine.preview on a screen-size
// copy (the engine decodes JPEGs at 1/2, 1/4 or 1/8 size for it), never a full-size decode while
// the options change. Requests are debounced; a newer one cancels the one running and an older
// result is dropped, so a slider drag shows only its latest position. A request may also show the
// saved file's look (JPEG or HEIC quality, a GIF's palette): the screen-size picture is saved in the
// chosen format in memory and read back, which also gives its size for an estimate.
//
// A tool whose chain puts a photo in as a layer (the engine works layers out at full size) asks
// for its preview on screen-size copies instead ([QuickPreviewRequest.onCopies]): each photo is
// previewed upright in sRGB once, wrapped as a bitmap and opened from memory, and the tool's chain
// is built over the copies, so a chain made from sizes relative to the photo looks as the export.
// A layout of many photos asks for smaller copies ([QuickPreviewRequest.copyPixels]); once a photo's
// copy exists the photo itself is closed, so only the copies stay in memory.
//
// The sources a preview reads stay open between requests and are closed once no request uses them.
// A request for the same picture as the one last shown gets it again without engine work. The
// screen hears of each copy ([QuickPreviewScheduler.onCopy]) to draw the live layer from it while a
// finger moves something (quick_tool_live.dart), and can ask for a photo's own pixels, upright in
// sRGB and screen-size, to pick a colour from ([QuickPreviewScheduler.photoPixels]).
// Pure Dart; nothing is logged.

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dovo_render/image.dart';
import 'package:meta/meta.dart';

import 'quick_tool_input.dart';
import 'quick_tool_run.dart';

/// The largest preview, in pixels: about a phone screen at full resolution.
const int quickPreviewMaxPixels = 2 << 20;

/// The most frames an animated preview plays.
const int quickPreviewMaxFrames = 120;

/// The pixels of an animated preview's frames together (about 24 MB of RGBA).
const int quickPreviewFramePixels = 6 << 20;

/// One preview to show.
@immutable
final class QuickPreviewRequest {
  /// [chain] (its output is ignored) over [inputs]. With [saveAs] the picture is shown as that
  /// format saves it; [size] is the chain's full-size result (width, height), so the copy saved
  /// for that is screen-size too.
  const QuickPreviewRequest({required ImageChain this.chain, required this.inputs, this.saveAs, this.size})
      : build = null,
        builder = null,
        copyPixels = null;

  /// The chain [build] makes over screen-size copies of [inputs] (upright, in sRGB, no larger than
  /// the preview), given what each copy says about itself: for chains that put a photo in as a
  /// layer, which the engine would otherwise decode at full size. [size] stays the full-size
  /// result's. [copyPixels] caps each copy below the preview's size (a contact sheet's cells).
  const QuickPreviewRequest.onCopies({
    required ImageChain Function(List<ImageFileInfo> infos) this.build,
    required this.inputs,
    this.saveAs,
    this.size,
    this.copyPixels,
  })  : chain = null,
        builder = null;

  /// A preview whose chain [builder] makes with the engine (a matte, a measured crop); the photos
  /// it opens stay open for the next request, the pictures it makes are closed after this one.
  const QuickPreviewRequest.built(QuickChainBuilder this.builder, {this.saveAs, this.size})
      : inputs = const [],
        chain = null,
        build = null,
        copyPixels = null;

  /// The photos the chain reads, in its input order (empty with [builder]).
  final List<QuickToolInput> inputs;

  /// What to show, over the photos themselves.
  final ImageChain? chain;

  /// What to show, over copies of the photos.
  final ImageChain Function(List<ImageFileInfo> infos)? build;

  /// Makes the chain with the engine, over the photos it opens.
  final QuickChainBuilder? builder;

  /// Shows the picture as saved this way (null: as the chain makes it).
  final ImageOutput? saveAs;

  /// The chain's full-size result, when known.
  final (int, int)? size;

  /// The largest copy of each photo [build] reads, in pixels (null: the preview's size).
  final int? copyPixels;
}

/// The smallest copy of a photo a preview makes.
const int _minCopyPixels = 1 << 16;

/// A preview to draw.
@immutable
final class QuickPreview {
  /// [pixels], and with a saved look a rough size of the full picture saved that way; an
  /// animation saved as one also has its [frames], which the preview plays.
  const QuickPreview(this.pixels, {this.estimatedBytes, this.frames = const []});

  /// The picture (an animation's first frame).
  final ImagePixels pixels;

  /// An animation's frames as saved, screen-size (empty: a still).
  final List<ImageFrame> frames;

  /// A rough size of the full picture in that format (scaled by the pixel count).
  final int? estimatedBytes;
}

/// Runs a tool's previews: debounced, the newest only.
final class QuickPreviewScheduler {
  /// Previews on [engine] at most [maxPixels] large, each [debounce] after the last request; the
  /// newest result or failure goes to [onPreview] / [onError].
  QuickPreviewScheduler({
    required this.engine,
    required this.onPreview,
    this.onError,
    this.onBusy,
    this.onCopy,
    this.debounce = const Duration(milliseconds: 120),
    this.maxPixels = quickPreviewMaxPixels,
  });

  /// The engine.
  final ImageEngine engine;

  /// Gets each newest preview.
  final void Function(QuickPreview preview) onPreview;

  /// Gets the newest request's failure.
  final void Function(ImageErrorCode code)? onError;

  /// Hears when a preview starts (true) and when the newest ends (false).
  final void Function(bool busy)? onBusy;

  /// Hears of each copy of a photo made for [QuickPreviewRequest.onCopies] (its pixels and what it
  /// says about itself, as the chain's build gets it) and of each copy closed (nulls).
  final void Function(QuickToolInput input, ImagePixels? pixels, ImageFileInfo? info)? onCopy;

  /// The wait after the last request.
  final Duration debounce;

  /// The largest preview.
  int maxPixels;

  final Map<QuickToolInput, Future<ImageSource>> _sources = {};
  final Map<QuickToolInput, ({int pixels, Future<ImageSource> source})> _copies = {};
  final Map<QuickToolInput, Future<ImagePixels>> _pixels = {};
  List<Object?>? _shownSignature;
  QuickPreview? _shown;
  Timer? _timer;
  ImageTask? _task;
  int _generation = 0;
  bool _disposed = false;

  /// What [input] says about itself (opens it, and keeps it open for the previews).
  Future<ImageFileInfo> info(QuickToolInput input) async => (await _open(input)).info;

  /// What [input] says about itself, without keeping it open (a tool that reads every photo's
  /// size: only one file is in memory at a time).
  Future<ImageFileInfo> describe(QuickToolInput input) async {
    if (_sources[input] case final open?) return (await open).info;
    final source = await engine.open(input.path);
    engine.close(source);
    return source.info;
  }

  /// [input]'s own pixels, upright in sRGB and at most the preview's size: its copy's, or made once
  /// and kept while the photo is open.
  Future<ImagePixels> photoPixels(QuickToolInput input) {
    if (_pixels[input] case final known?) return known;
    final made = _pixels[input] = () async {
      final source = await _open(input);
      return engine.preview(
        ImageChain.input(ops: const [ImageOrient.upright(), ImageConvert(ImageColourSpace.srgb)]),
        [source],
        maxPixels: maxPixels,
      );
    }();
    made.then((_) {}, onError: (Object _) {
      if (identical(_pixels[input], made)) _pixels.remove(input);
    });
    return made;
  }

  /// Asks for [request]'s preview, replacing any earlier request.
  void request(QuickPreviewRequest request) {
    if (_disposed) return;
    final generation = ++_generation;
    _timer?.cancel();
    _task?.cancel();
    onBusy?.call(true);
    _timer = Timer(debounce, () => unawaited(_run(generation, request)));
  }

  /// Drops pending work and closes every source but [keep]'s (the screen is about to run the tool
  /// on full-size pictures, or the photos changed).
  Future<void> release({Iterable<QuickToolInput> keep = const []}) async {
    _generation++;
    _timer?.cancel();
    _task?.cancel();
    await _closeAllBut(keep);
  }

  /// Stops everything and closes the sources.
  Future<void> dispose() async {
    _disposed = true;
    await release();
  }

  Future<ImageSource> _open(QuickToolInput input) {
    if (_sources[input] case final open?) return open;
    final open = _sources[input] = engine.open(input.path);
    // A failed open is forgotten, so a later request tries again.
    open.then((_) {}, onError: (Object _) {
      if (identical(_sources[input], open)) _sources.remove(input);
    });
    return open;
  }

  /// A copy of [input] at most [pixels] large (the preview's size when null): its preview, upright
  /// in sRGB, as a bitmap opened from memory; the photo itself is closed once the copy exists. Made
  /// once and shared by the requests after it (a larger one replaces it), so no request's cancel
  /// stops it.
  Future<ImageSource> _copy(QuickToolInput input, int? pixels) {
    final wanted = math.min(maxPixels, math.max(_minCopyPixels, pixels ?? maxPixels));
    final known = _copies[input];
    if (known != null && known.pixels >= wanted) return known.source;
    late final Future<ImageSource> open;
    open = () async {
      final source = await _open(input);
      final pixels = await engine.preview(
        ImageChain.input(ops: const [ImageOrient.upright(), ImageConvert(ImageColourSpace.srgb)]),
        [source],
        maxPixels: wanted,
      );
      final copy = await engine.openBytes(quickBitmapOf(pixels));
      final info = _copyInfo(source.info, pixels);
      if (identical(_copies[input]?.source, open)) {
        _pixels[input] = Future.value(pixels);
        onCopy?.call(input, pixels, info);
      }
      // The copy stands in for the photo from now on.
      if (_sources.remove(input) case final original?) await _closeQuietly(original);
      return ImageSource(copy.handle, info);
    }();
    _copies[input] = (pixels: wanted, source: open);
    // A failed copy is forgotten, so a later request tries again; a smaller one it replaced is
    // closed once the new one exists.
    open.then((_) {
      if (known != null) unawaited(_closeQuietly(known.source));
    }, onError: (Object _) {
      if (identical(_copies[input]?.source, open)) _copies.remove(input);
    });
    return open;
  }

  Future<void> _run(int generation, QuickPreviewRequest request) async {
    bool stale() => _disposed || generation != _generation;
    final task = _task = ImageTask();
    // Pictures a built request made: closed once its preview is done.
    final made = <ImageSource>[];
    try {
      final ImageChain chain;
      final List<ImageSource> sources;
      if (request.builder case final builder?) {
        final used = <QuickToolInput>{};
        final result = await builder(QuickChainContext(
          engine: engine,
          task: task,
          open: (photo) {
            used.add(photo);
            return _open(photo);
          },
          openBytes: (bytes) async {
            final source = await engine.openBytes(bytes);
            made.add(source);
            return source;
          },
        ));
        if (stale()) return;
        await _closeAllBut(used);
        chain = result.chain;
        sources = result.sources;
      } else {
        final build = request.build;
        sources = [
          for (final input in request.inputs)
            build == null ? await _open(input) : await _copy(input, request.copyPixels)
        ];
        if (stale()) return;
        // Sources no request reads any more are closed.
        await _closeAllBut(request.inputs);
        chain = build == null ? request.chain! : build([for (final s in sources) s.info]);
      }
      final saveAs = request.saveAs;
      // A built request makes new pictures each time, so it never reuses the last one.
      final signature = request.builder != null
          ? null
          : [
              ...request.inputs,
              request.build == null ? null : request.copyPixels,
              request.size,
              maxPixels,
              Object.hashAll((saveAs == null ? chain : chain.savedAs(saveAs)).encode()),
            ];
      if (_shown case final shown? when signature != null && _listEquals(signature, _shownSignature)) {
        onPreview(shown);
        return;
      }
      void show(QuickPreview preview) {
        _shown = preview;
        _shownSignature = signature;
        onPreview(preview);
      }

      if (saveAs == null) {
        final pixels = await engine.preview(chain, sources, maxPixels: maxPixels, task: task);
        if (!stale()) show(QuickPreview(pixels));
        return;
      }
      var encoded = chain;
      var scale = 1.0;
      if (request.size case (final w, final h) when w * h > maxPixels) {
        scale = math.sqrt(maxPixels / (w * h));
        encoded = encoded.then(ImageResize(math.max(1, (w * scale).round()), math.max(1, (h * scale).round()),
            filter: ImageResizeFilter.area));
      }
      final bytes = await engine.encode(encoded.savedAs(saveAs), sources, task: task);
      if (stale()) return;
      final saved = await engine.openBytes(bytes);
      try {
        final estimate = (bytes.length / (scale * scale)).round();
        if (saveAs.frames == ImageFrames.animation && saved.info.frames > 1) {
          // Every frame as saved (a GIF's palette included), small enough to hold them all.
          final count = math.min(saved.info.frames, quickPreviewMaxFrames);
          final each = math.max(1 << 14, math.min(maxPixels, quickPreviewFramePixels ~/ count));
          final frames = await engine.frames(saved, count: count, maxPixels: each, task: task);
          if (stale() || frames.isEmpty) return;
          show(QuickPreview(frames.first.pixels, estimatedBytes: estimate, frames: frames));
          return;
        }
        final pixels = await engine.preview(ImageChain.input(), [saved], maxPixels: maxPixels, task: task);
        if (stale()) return;
        show(QuickPreview(pixels, estimatedBytes: estimate));
      } finally {
        engine.close(saved);
      }
    } on ImageEngineException catch (e) {
      if (!stale() && e.code != ImageErrorCode.cancelled) onError?.call(e.code);
    } on Object {
      if (!stale()) onError?.call(ImageErrorCode.fault);
    } finally {
      task.detach();
      for (final source in made) {
        engine.close(source);
      }
      if (!stale()) onBusy?.call(false);
    }
  }

  Future<void> _closeAllBut(Iterable<QuickToolInput> keep) async {
    final kept = keep.toSet();
    _pixels.removeWhere((k, _) => !kept.contains(k));
    for (final input in _copies.keys.where((k) => !kept.contains(k)).toList()) {
      onCopy?.call(input, null, null);
      await _closeQuietly(_copies.remove(input)!.source);
    }
    for (final input in _sources.keys.where((k) => !kept.contains(k)).toList()) {
      await _closeQuietly(_sources.remove(input)!);
    }
  }

  Future<void> _closeQuietly(Future<ImageSource> source) async {
    try {
      engine.close(await source);
    } on Object {
      // It never opened.
    }
  }
}

bool _listEquals(List<Object?> a, List<Object?>? b) {
  if (b == null || a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

/// [pixels] as RGBA (gray pictures get their value in each colour and opaque alpha).
Uint8List quickRgba(ImagePixels pixels) {
  final count = pixels.width * pixels.height;
  if (pixels.channels == 4) return pixels.bytes;
  final out = Uint8List(count * 4);
  for (var i = 0, o = 0; i < count; i++, o += 4) {
    final v = pixels.bytes[i];
    out[o] = v;
    out[o + 1] = v;
    out[o + 2] = v;
    out[o + 3] = 255;
  }
  return out;
}

/// [pixels] (straight alpha, as the engine hands them out) as premultiplied RGBA, the form raw
/// pixels are drawn from: a see-through pixel left straight would add its colour to what is under it.
Uint8List quickPremultipliedRgba(ImagePixels pixels) {
  final rgba = quickRgba(pixels);
  var i = 3;
  while (i < rgba.length && rgba[i] == 255) {
    i += 4;
  }
  if (i >= rgba.length) return rgba;
  final out = Uint8List.fromList(rgba);
  for (var o = 0; o < out.length; o += 4) {
    final a = out[o + 3];
    if (a == 255) continue;
    out[o] = (out[o] * a + 127) ~/ 255;
    out[o + 1] = (out[o + 1] * a + 127) ~/ 255;
    out[o + 2] = (out[o + 2] * a + 127) ~/ 255;
  }
  return out;
}

/// What a screen-size copy of a photo described by [info] says about itself: the copy's size,
/// upright; the photo's format and file size.
ImageFileInfo _copyInfo(ImageFileInfo info, ImagePixels pixels) => ImageFileInfo(
      format: info.format,
      width: pixels.width,
      height: pixels.height,
      bytes: info.bytes,
      hasAlpha: info.hasAlpha,
    );

/// [pixels] as a BMP file: 24-bit when every pixel is opaque (as a photo without alpha reads), else
/// 32-bit with an alpha mask, rows top down (a picture the engine opens again from memory).
Uint8List quickBitmapOf(ImagePixels pixels) {
  final w = pixels.width, h = pixels.height, n = w * h;
  final src = pixels.bytes;
  final gray = pixels.channels == 1;
  var opaque = true;
  if (!gray) {
    for (var i = 3; i < n * 4; i += 4) {
      if (src[i] != 255) {
        opaque = false;
        break;
      }
    }
  }
  const header = 14 + 108;
  final stride = opaque ? (w * 3 + 3) & ~3 : w * 4;
  final out = Uint8List(header + stride * h);
  final d = ByteData.sublistView(out)
    ..setUint8(0, 0x42)
    ..setUint8(1, 0x4D)
    ..setUint32(2, out.length, Endian.little)
    ..setUint32(10, header, Endian.little)
    ..setUint32(14, 108, Endian.little)
    ..setInt32(18, w, Endian.little)
    ..setInt32(22, -h, Endian.little)
    ..setUint16(26, 1, Endian.little)
    ..setUint16(28, opaque ? 24 : 32, Endian.little)
    ..setUint32(30, opaque ? 0 : 3, Endian.little)
    ..setUint32(34, stride * h, Endian.little)
    ..setUint32(70, 0x73524742, Endian.little); // 'sRGB'
  if (opaque) {
    for (var y = 0, o = header; y < h; y++, o = header + y * stride) {
      for (var x = 0; x < w; x++, o += 3) {
        final i = gray ? y * w + x : (y * w + x) * 4;
        // BGR.
        out[o] = src[gray ? i : i + 2];
        out[o + 1] = src[gray ? i : i + 1];
        out[o + 2] = src[i];
      }
    }
  } else {
    // RGBA in memory order, through bit fields.
    d
      ..setUint32(54, 0x000000FF, Endian.little)
      ..setUint32(58, 0x0000FF00, Endian.little)
      ..setUint32(62, 0x00FF0000, Endian.little)
      ..setUint32(66, 0xFF000000, Endian.little);
    out.setRange(header, header + n * 4, src);
  }
  return out;
}
