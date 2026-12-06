// A deterministic image engine for widget and unit tests: sources are described by [infos] (or a
// 4000 x 3000 JPEG), previews are a flat grey of the size the chain's start fits into, saves are
// recorded (and write nothing), and every call is logged in [calls]. A failure registered in
// [failNext] under a call's name is thrown once.

import 'dart:math' as math;
import 'dart:typed_data';

import '../image/image_chain.dart';
import '../image/image_engine.dart';

/// The fake image engine for widget tests (ARCH §12.8).
final class FakeImageEngine implements ImageEngine {
  /// Every feature by default.
  FakeImageEngine({this.features = const ImageFeatures(readHeif: true, writeHeic: true, subject: true, text: true, things: true, findText: true)});

  @override
  final ImageFeatures features;

  /// What [open] says about a path (a 4000 x 3000 JPEG when it isn't listed).
  final Map<String, ImageFileInfo> infos = {};

  /// What [subjectThings] finds in a picture (null: the left half as the subject and its one thing).
  List<ImagePixels> Function(ImagePixels picture)? things;

  /// The `keepText` of the last [subjectThings].
  bool lastKeepText = false;

  /// Every call by name: open, openBytes, close, preview, frames, save, encode, subjectThings,
  /// setCacheLimit.
  final List<String> calls = [];

  /// A failure thrown once by the next call of that name.
  final Map<String, ImageEngineException> failNext = {};

  /// Every chain saved or encoded, with its path (null: encoded) and recipe bytes.
  final List<(ImageChain, String?, Uint8List)> saved = [];

  final Set<int> _open = {};
  int _next = 1;
  /// The last [setCacheLimit].
  int cacheLimit = 96 << 20;

  /// Sources open now.
  int get openSources => _open.length;

  void _call(String name) {
    calls.add(name);
    final failure = failNext.remove(name);
    if (failure != null) throw failure;
  }

  ImageSource _source(ImageFileInfo info) {
    final s = ImageSource(_next++, info);
    _open.add(s.handle);
    return s;
  }

  @override
  Future<ImageSource> open(String path) async {
    _call('open');
    return _source(infos[path] ?? const ImageFileInfo(format: 'jpeg', width: 4000, height: 3000));
  }

  @override
  Future<ImageSource> openBytes(Uint8List bytes) async {
    _call('openBytes');
    return _source(ImageFileInfo(format: 'png', width: 64, height: 64, bytes: bytes.length));
  }

  @override
  void close(ImageSource source) {
    calls.add('close');
    _open.remove(source.handle);
  }

  @override
  Future<ImagePixels> preview(ImageChain chain, List<ImageSource> inputs, {int maxPixels = 1 << 20, ImageTask? task}) async {
    _call('preview');
    _checkOpen(inputs);
    chain.encode();
    final (w, h) = inputs.isEmpty ? (64, 64) : (inputs.first.info.displayWidth, inputs.first.info.displayHeight);
    final s = math.min(1.0, math.sqrt(maxPixels / (w * h)));
    final (pw, ph) = (math.max(1, (w * s).floor()), math.max(1, (h * s).floor()));
    task?.report(1);
    return ImagePixels(pw, ph, 4, Uint8List(pw * ph * 4)..fillRange(0, pw * ph * 4, 128));
  }

  @override
  Future<List<ImageFrame>> frames(ImageSource source, {int first = 0, int count = 1, int maxPixels = 0, ImageTask? task}) async {
    _call('frames');
    _checkOpen([source]);
    final n = math.max(0, math.min(count, source.info.frames - first));
    if (n == 0) throw const ImageEngineException(ImageErrorCode.chain, "a frame the input doesn't have");
    return [for (var i = 0; i < n; i++) ImageFrame(ImagePixels(1, 1, 4, Uint8List(4)), const Duration(milliseconds: 100))];
  }

  @override
  Future<void> save(ImageChain chain, List<ImageSource> inputs, String path, {ImageTask? task}) async {
    _call('save');
    _run(chain, inputs, path, task);
  }

  @override
  Future<Uint8List> encode(ImageChain chain, List<ImageSource> inputs, {ImageTask? task}) async {
    _call('encode');
    _run(chain, inputs, null, task);
    return Uint8List.fromList('FAKE'.codeUnits);
  }

  @override
  Future<List<ImagePixels>> subjectThings(ImagePixels picture, {bool keepText = false, ImageTask? task}) async {
    _call('subjectThings');
    lastKeepText = keepText;
    final make = things;
    if (make != null) return make(picture);
    final (w, h) = (picture.width, picture.height);
    final half = Uint8List(w * h);
    for (var i = 0; i < half.length; i++) {
      if (i % w < w ~/ 2) half[i] = 255;
    }
    return [ImagePixels(w, h, 1, half), ImagePixels(w, h, 1, Uint8List.fromList(half))];
  }

  @override
  void setCacheLimit(int bytes) {
    calls.add('setCacheLimit');
    cacheLimit = bytes;
  }

  void _run(ImageChain chain, List<ImageSource> inputs, String? path, ImageTask? task) {
    _checkOpen(inputs);
    if (task?.isCancelled ?? false) throw const ImageEngineException(ImageErrorCode.cancelled, 'cancelled');
    if (chain.output == null) throw const ImageEngineException(ImageErrorCode.chain, 'recipe: a recipe without an output');
    saved.add((chain, path, chain.encode()));
    task?.report(1);
  }

  void _checkOpen(List<ImageSource> inputs) {
    for (final s in inputs) {
      if (!_open.contains(s.handle)) throw const ImageEngineException(ImageErrorCode.argument, 'a closed source');
    }
  }
}
