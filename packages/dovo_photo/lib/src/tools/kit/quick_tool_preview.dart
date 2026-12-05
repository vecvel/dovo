// The live preview of a photo tool: the tool's chain run by ImageEngine.preview on a screen-size
// copy (the engine decodes JPEGs at 1/2, 1/4 or 1/8 size for it), never a full-size decode while
// the options change. Requests are debounced; a newer one cancels the one running and an older
// result is dropped, so a slider drag shows only its latest position. A request may also show the
// saved file's look (JPEG or HEIC quality, a GIF's palette): the screen-size picture is saved in the
// chosen format in memory and read back, which also gives its size for an estimate.
//
// The sources a preview reads stay open between requests and are closed once no request uses them.
// Pure Dart; nothing is logged.

import 'dart:async';
import 'dart:math' as math;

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
  const QuickPreviewRequest({required this.inputs, required ImageChain this.chain, this.saveAs, this.size}) : build = null;

  /// A preview whose chain [build] makes with the engine (a matte, a measured crop); the photos it
  /// opens stay open for the next request, the pictures it makes are closed after this one.
  const QuickPreviewRequest.built(QuickChainBuilder this.build, {this.saveAs, this.size})
      : inputs = const [],
        chain = null;

  /// The photos the chain reads, in its input order (empty with [build]).
  final List<QuickToolInput> inputs;

  /// What to show (null: [build] makes it).
  final ImageChain? chain;

  /// Makes the chain (null: [chain]).
  final QuickChainBuilder? build;

  /// Shows the picture as saved this way (null: as the chain makes it).
  final ImageOutput? saveAs;

  /// The chain's full-size result, when known.
  final (int, int)? size;
}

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
  Timer? _timer;
  ImageTask? _task;
  int _generation = 0;
  bool _disposed = false;

  /// What [input] says about itself (opens it, and keeps it open for the previews).
  Future<ImageFileInfo> info(QuickToolInput input) async => (await _open(input)).info;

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
    // Pictures a built request made: closed once its preview is done.
    final made = <ImageSource>[];
    try {
      final ImageChain built;
      final List<ImageSource> sources;
      if (request.build case final build?) {
        final used = <QuickToolInput>{};
        final result = await build(QuickChainContext(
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
        built = result.chain;
        sources = result.sources;
      } else {
        sources = [for (final input in request.inputs) await _open(input)];
        if (stale()) return;
        // Sources no request reads any more are closed.
        await _closeAllBut(request.inputs);
        built = request.chain!;
      }
      final saveAs = request.saveAs;
      if (saveAs == null) {
        final pixels = await engine.preview(built, sources, maxPixels: maxPixels, task: task);
        if (!stale()) onPreview(QuickPreview(pixels));
        return;
      }
      var chain = built;
      var scale = 1.0;
      if (request.size case (final w, final h) when w * h > maxPixels) {
        scale = math.sqrt(maxPixels / (w * h));
        chain = chain.then(ImageResize(math.max(1, (w * scale).round()), math.max(1, (h * scale).round()), filter: ImageResizeFilter.area));
      }
      final bytes = await engine.encode(chain.savedAs(saveAs), sources, task: task);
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
          onPreview(QuickPreview(frames.first.pixels, estimatedBytes: estimate, frames: frames));
          return;
        }
        final pixels = await engine.preview(ImageChain.input(), [saved], maxPixels: maxPixels, task: task);
        if (stale()) return;
        onPreview(QuickPreview(pixels, estimatedBytes: estimate));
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
    for (final input in _sources.keys.where((k) => !kept.contains(k)).toList()) {
      final source = _sources.remove(input)!;
      try {
        engine.close(await source);
      } on Object {
        // It never opened.
      }
    }
  }
}
