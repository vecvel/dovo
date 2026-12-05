// The live preview of a photo tool: the tool's chain run by ImageEngine.preview on a screen-size
// copy (the engine decodes JPEGs at 1/2, 1/4 or 1/8 size for it), never a full-size decode while
// the options change. Requests are debounced; a newer one cancels the one running and an older
// result is dropped, so a slider drag shows only its latest position. A request may also show the
// saved file's look (JPEG or HEIC quality, a GIF's palette): the screen-size picture is saved in the
// chosen format in memory and read back, which also gives its size for an estimate.
//
// The sources a preview reads stay open between requests and are closed once no request uses them.
// A tool that lays several photos out (Combine, Contact sheet, Compare) asks for screen-size copies
// of them instead ([QuickPreviewRequest.proxyPixels]): each photo is previewed once, small, upright
// and in sRGB, and handed back to the engine as an in-memory file, so a layout's preview never
// reads a full-size picture and stays quick while its options change. A request that asks for the
// same picture as the last one shown gets that picture again without engine work.
//
// Pure Dart; nothing is logged.

import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dovo_render/image.dart';
import 'package:meta/meta.dart';

import 'quick_tool_input.dart';

/// The largest preview, in pixels: about a phone screen at full resolution.
const int quickPreviewMaxPixels = 2 << 20;

/// One preview to show.
@immutable
final class QuickPreviewRequest {
  /// [chain] (its output is ignored) over [inputs]. With [saveAs] the picture is shown as that
  /// format saves it; [size] is the chain's full-size result (width, height), so the copy saved
  /// for that is screen-size too. With [proxyPixels] the chain reads copies of the inputs at most
  /// that large, already upright and in sRGB (their orientation is 1 and they have no profile).
  const QuickPreviewRequest({required this.inputs, required this.chain, this.saveAs, this.size, this.proxyPixels});

  /// The photos the chain reads, in its input order.
  final List<QuickToolInput> inputs;

  /// What to show.
  final ImageChain chain;

  /// Shows the picture as saved this way (null: as the chain makes it).
  final ImageOutput? saveAs;

  /// The chain's full-size result, when known.
  final (int, int)? size;

  /// The largest copy of each input the chain reads (null: the inputs themselves).
  final int? proxyPixels;

  /// What the request asks for at [maxPixels], to tell it apart from another.
  List<Object?> _signature(int maxPixels) => [
        ...inputs,
        proxyPixels,
        size,
        maxPixels,
        Object.hashAll((saveAs == null ? chain : chain.savedAs(saveAs!)).encode()),
      ];
}

/// The smallest copy of a photo a preview asks for, and the largest (a phone screen).
const int _minProxyPixels = 1 << 16;

/// A preview to draw.
@immutable
final class QuickPreview {
  /// [pixels], and with a saved look a rough size of the full picture saved that way.
  const QuickPreview(this.pixels, {this.estimatedBytes});

  /// The picture.
  final ImagePixels pixels;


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

  /// The wait after the last request.
  final Duration debounce;

  /// The largest preview.
  int maxPixels;

  final Map<QuickToolInput, Future<ImageSource>> _sources = {};
  final Map<QuickToolInput, ({int pixels, Future<ImageSource> source})> _proxies = {};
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

  Future<void> _run(int generation, QuickPreviewRequest request) async {
    bool stale() => _disposed || generation != _generation;
    final task = _task = ImageTask();
    try {
      final signature = request._signature(maxPixels);
      if (_shown != null && _listEquals(signature, _shownSignature)) {
        if (!stale()) onPreview(_shown!);
        return;
      }
      final proxy = request.proxyPixels;
      final sources = [
        for (final input in request.inputs) proxy == null ? await _open(input) : await _proxy(input, proxy),
      ];
      if (stale()) return;
      // Sources no request reads any more are closed.
      await _closeAllBut(request.inputs);
      void show(QuickPreview preview) {
        _shown = preview;
        _shownSignature = signature;
        onPreview(preview);
      }

      final saveAs = request.saveAs;
      if (saveAs == null) {
        final pixels = await engine.preview(request.chain, sources, maxPixels: maxPixels, task: task);
        if (!stale()) show(QuickPreview(pixels));
        return;
      }
      var chain = request.chain;
      var scale = 1.0;
      if (request.size case (final w, final h) when w * h > maxPixels) {
        scale = math.sqrt(maxPixels / (w * h));
        chain = chain.then(ImageResize(math.max(1, (w * scale).round()), math.max(1, (h * scale).round()), filter: ImageResizeFilter.area));
      }
      final bytes = await engine.encode(chain.savedAs(saveAs), sources, task: task);
      if (stale()) return;
      final saved = await engine.openBytes(bytes);
      try {
        final pixels = await engine.preview(ImageChain.input(), [saved], maxPixels: maxPixels, task: task);
        if (stale()) return;
        show(QuickPreview(pixels, estimatedBytes: (bytes.length / (scale * scale)).round()));
      } finally {
        engine.close(saved);
      }
    } on ImageEngineException catch (e) {
      if (!stale() && e.code != ImageErrorCode.cancelled) onError?.call(e.code);
    } on Object {
      if (!stale()) onError?.call(ImageErrorCode.fault);
    } finally {
      task.detach();
      if (!stale()) onBusy?.call(false);
    }
  }

  /// A copy of [input] at least [pixels] large (or the whole photo when smaller), upright and in
  /// sRGB. Made once from a screen-size preview; the photo itself is closed once its copy exists.
  /// A newer request may wait on a copy an older one started, so making it isn't cancelled.
  Future<ImageSource> _proxy(QuickToolInput input, int pixels) {
    final wanted = pixels.clamp(_minProxyPixels, quickPreviewMaxPixels);
    final known = _proxies[input];
    if (known != null && known.pixels >= wanted) return known.source;
    final made = () async {
      final original = await _open(input);
      final info = original.info;
      final picture = await engine.preview(
        ImageChain.input(ops: [const ImageOrient.upright(), if (info.hasProfile) const ImageConvert(ImageColourSpace.srgb)]),
        [original],
        maxPixels: wanted,
      );
      final proxy = await engine.openBytes(quickPixelsFile(picture));
      // The copy stands in for the photo from now on.
      if (_sources.remove(input) case final open?) await _closeQuietly(open);
      return proxy;
    }();
    _proxies[input] = (pixels: wanted, source: made);
    // A failed copy is forgotten, so a later request tries again; a smaller one it replaced is
    // closed once the new one exists.
    made.then((_) {
      if (known != null) unawaited(_closeQuietly(known.source));
    }, onError: (Object _) {
      if (identical(_proxies[input]?.source, made)) _proxies.remove(input);
    });
    return made;
  }

  Future<void> _closeAllBut(Iterable<QuickToolInput> keep) async {
    final kept = keep.toSet();
    for (final input in _sources.keys.where((k) => !kept.contains(k)).toList()) {
      await _closeQuietly(_sources.remove(input)!);
    }
    for (final input in _proxies.keys.where((k) => !kept.contains(k)).toList()) {
      await _closeQuietly(_proxies.remove(input)!.source);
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

/// [pixels] as a file the engine opens: an uncompressed 32-bit bitmap, top row first, in sRGB, its
/// channel masks set to the RGBA byte order so the rows are copied as they are.
Uint8List quickPixelsFile(ImagePixels pixels) {
  const header = 14 + 108;
  final (w, h) = (pixels.width, pixels.height);
  final rgba = quickRgba(pixels);
  final out = Uint8List(header + rgba.length);
  final d = ByteData.sublistView(out);
  const le = Endian.little;
  out
    ..[0] = 0x42 // "BM"
    ..[1] = 0x4D;
  d
    ..setUint32(2, out.length, le)
    ..setUint32(10, header, le)
    ..setUint32(14, 108, le) // BITMAPV4HEADER
    ..setInt32(18, w, le)
    ..setInt32(22, -h, le) // top row first
    ..setUint16(26, 1, le)
    ..setUint16(28, 32, le)
    ..setUint32(30, 3, le) // bit fields
    ..setUint32(34, rgba.length, le)
    ..setUint32(38, 2835, le) // 72 dpi
    ..setUint32(42, 2835, le)
    ..setUint32(54, 0x000000FF, le) // red, green, blue, alpha: the bytes in order
    ..setUint32(58, 0x0000FF00, le)
    ..setUint32(62, 0x00FF0000, le)
    ..setUint32(66, 0xFF000000, le)
    ..setUint32(70, 0x73524742, le); // sRGB
  out.setRange(header, out.length, rgba);
  return out;
}
