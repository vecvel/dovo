// The image engine on the device: the core's dovo_img_* C interface (one binding for every
// platform; the platform's own HEIC, subject and text functions are registered with the core by
// the plugin). Work runs in a short-lived isolate; the job it runs under stays with the caller's
// isolate, which polls its progress and can cancel it meanwhile.

import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import '../../image/image_chain.dart';
import '../../image/image_engine.dart';

/// The image engine of the core linked into the app.
final class FfiImageEngine implements ImageEngine {
  FfiImageEngine._(this._library, this._b);

  /// The engine of the core linked into the app ([libraryPath]: another build of it), or null
  /// when the core has no image engine.
  static FfiImageEngine? load({String? libraryPath}) {
    try {
      final l = _openCore(libraryPath);
      return _Core.available(l) ? FfiImageEngine._(libraryPath, _Core(l)) : null;
    } on ArgumentError {
      return null;
    }
  }

  final String? _library;
  final _Core _b;

  /// The most pixels a job reads or makes (0: the core's, 400 MP).
  int maxPixels = 0;

  /// The most bytes of samples one picture of a job takes (0: the core's, 2 GB).
  int maxBytes = 0;

  /// A folder for tiles of steps that read out of order (null: they work in memory).
  String? scratchFolder;

  /// How often a task's progress is read.
  static const _poll = Duration(milliseconds: 50);

  @override
  late final ImageFeatures features = ImageFeatures.fromBits(_b.features());

  @override
  Future<ImageSource> open(String path) {
    final library = _library;
    return Isolate.run(() => _open(library, path: path));
  }

  @override
  Future<ImageSource> openBytes(Uint8List bytes) {
    final library = _library;
    return Isolate.run(() => _open(library, bytes: bytes));
  }

  @override
  void close(ImageSource source) => _b.sourceFree(Pointer.fromAddress(source.handle));

  @override
  void setCacheLimit(int bytes) => _b.cacheLimit(bytes);

  @override
  Future<ImagePixels> preview(ImageChain chain, List<ImageSource> inputs, {int maxPixels = 1 << 20, ImageTask? task}) {
    final library = _library;
    final recipe = chain.encode();
    final sources = [for (final s in inputs) s.handle];
    return _work(task, (job) => Isolate.run(() => _preview(library, job, recipe, sources, maxPixels)));
  }

  @override
  Future<List<ImageFrame>> frames(ImageSource source, {int first = 0, int count = 1, int maxPixels = 0, ImageTask? task}) {
    final library = _library;
    final handle = source.handle;
    return _work(task, (job) => Isolate.run(() => _frames(library, job, handle, first, count, maxPixels)));
  }

  @override
  Future<void> save(ImageChain chain, List<ImageSource> inputs, String path, {ImageTask? task}) {
    final library = _library;
    final recipe = chain.encode();
    final sources = [for (final s in inputs) s.handle];
    return _work(task, (job) => Isolate.run(() => _save(library, job, recipe, sources, path)));
  }

  @override
  Future<Uint8List> encode(ImageChain chain, List<ImageSource> inputs, {ImageTask? task}) {
    final library = _library;
    final recipe = chain.encode();
    final sources = [for (final s in inputs) s.handle];
    return _work(task, (job) => Isolate.run(() => _encode(library, job, recipe, sources)));
  }

  @override
  Future<List<ImagePixels>> subjectThings(ImagePixels picture, {bool keepText = false, ImageTask? task}) {
    final library = _library;
    return _work(task, (job) => Isolate.run(() => _things(library, job, picture, keepText)));
  }

  /// Runs [body] under a new job: its limits set, its progress reported to [task], cancelled by it.
  Future<T> _work<T>(ImageTask? task, Future<T> Function(int job) body) async {
    final job = _b.jobNew();
    if (job == nullptr) throw const ImageEngineException(ImageErrorCode.fault, 'no job');
    _b.jobSetLimits(job, maxPixels, maxBytes);
    final scratch = scratchFolder;
    if (scratch != null) _b.withText(scratch, (p) => _b.jobSetScratch(job, p));
    Timer? timer;
    if (task != null) {
      task.attach(() => _b.jobCancel(job));
      timer = Timer.periodic(_poll, (_) => task.report(_b.jobProgress(job)));
    }
    try {
      final r = await body(job.address);
      task?.report(1);
      return r;
    } finally {
      timer?.cancel();
      task?.detach();
      _b.jobFree(job);
    }
  }
}

// MARK: - In the worker isolate

ImageSource _open(String? library, {String? path, Uint8List? bytes}) {
  final b = _Core(_openCore(library));
  return b.scratch(4, (error) {
    final code = error.cast<Int32>();
    final source = path != null ? b.withText(path, (p) => b.openPath(p, code)) : b.withBytes(bytes!, (p) => b.openMemory(p, bytes.length, code));
    if (source == nullptr) {
      final c = ImageErrorCode.of(code.value);
      throw ImageEngineException(c, path != null ? 'opening $path' : 'opening a picture in memory');
    }
    final json = jsonDecode(utf8.decode(b.take(b.info(source)))) as Map<String, Object?>;
    return ImageSource(source.address, ImageFileInfo.fromJson(json));
  });
}

void _check(_Core b, int job, int code) {
  if (code == 0) return;
  final (c, message) = b.error(Pointer.fromAddress(job));
  throw ImageEngineException(ImageErrorCode.of(c == 0 ? code : c), message);
}

/// Runs [f] with the recipe and the source list in the core's memory.
T _withInputs<T>(_Core b, Uint8List recipe, List<int> sources, T Function(Pointer<Uint8> recipe, Pointer<Pointer<Void>> sources) f) =>
    b.withBytes(recipe, (r) => b.scratch(sources.length * sizeOf<Pointer<Void>>(), (s) {
          final list = s.cast<Pointer<Void>>();
          for (var i = 0; i < sources.length; i++) {
            list[i] = Pointer.fromAddress(sources[i]);
          }
          return f(r, list);
        }));

ImagePixels _pixels(_Core b, Pointer<_Pixels> out, int frame) {
  final p = out.ref;
  final size = p.width * p.height * p.channels;
  return ImagePixels(p.width, p.height, p.channels, Uint8List.fromList(p.ptr.asTypedList(p.len).sublist(frame * size, (frame + 1) * size)));
}

ImagePixels _preview(String? library, int job, Uint8List recipe, List<int> sources, int maxPixels) {
  final b = _Core(_openCore(library));
  return _withInputs(b, recipe, sources, (r, s) {
    return b.scratch(sizeOf<_Pixels>(), (o) {
      final out = o.cast<_Pixels>();
      _check(b, job, b.preview(Pointer.fromAddress(job), r, recipe.length, s, sources.length, maxPixels, out));
      try {
        return _pixels(b, out, 0);
      } finally {
        b.pixelsFree(out.ref);
      }
    });
  });
}

List<ImageFrame> _frames(String? library, int job, int source, int first, int count, int maxPixels) {
  final b = _Core(_openCore(library));
  return b.scratch(sizeOf<_Pixels>() + 4 * count, (o) {
    final out = o.cast<_Pixels>();
    final delays = Pointer<Uint32>.fromAddress(o.address + sizeOf<_Pixels>());
    _check(b, job, b.frames(Pointer.fromAddress(job), Pointer.fromAddress(source), first, count, maxPixels, out, delays));
    try {
      return [for (var i = 0; i < out.ref.frames; i++) ImageFrame(_pixels(b, out, i), Duration(milliseconds: delays[i]))];
    } finally {
      b.pixelsFree(out.ref);
    }
  });
}

List<ImagePixels> _things(String? library, int job, ImagePixels picture, bool keepText) {
  final b = _Core(_openCore(library));
  if (picture.channels != 4) throw const ImageEngineException(ImageErrorCode.argument, 'an RGBA picture');
  return b.withBytes(picture.bytes, (bytes) {
    return b.scratch(2 * sizeOf<_Pixels>(), (o) {
      final input = o.cast<_Pixels>();
      final out = Pointer<_Pixels>.fromAddress(o.address + sizeOf<_Pixels>());
      input.ref
        ..ptr = bytes
        ..len = picture.bytes.length
        ..cap = 0
        ..width = picture.width
        ..height = picture.height
        ..channels = 4
        ..frames = 1;
      _check(b, job, b.subjectThings(Pointer.fromAddress(job), input, keepText ? 1 : 0, out));
      try {
        return [for (var i = 0; i < out.ref.frames; i++) _pixels(b, out, i)];
      } finally {
        b.pixelsFree(out.ref);
      }
    });
  });
}

void _save(String? library, int job, Uint8List recipe, List<int> sources, String path) {
  final b = _Core(_openCore(library));
  _withInputs(b, recipe, sources, (r, s) {
    b.withText(path, (p) => _check(b, job, b.run(Pointer.fromAddress(job), r, recipe.length, s, sources.length, p)));
  });
}

Uint8List _encode(String? library, int job, Uint8List recipe, List<int> sources) {
  final b = _Core(_openCore(library));
  return _withInputs(b, recipe, sources, (r, s) {
    return b.scratch(sizeOf<_Buffer>(), (o) {
      final out = o.cast<_Buffer>();
      _check(b, job, b.runToBuffer(Pointer.fromAddress(job), r, recipe.length, s, sources.length, out));
      return b.take(out.ref);
    });
  });
}

// MARK: - The C interface
//
// The core's dovo_img_* functions (packages/dovo_media_engine/core/include/dovo_core.h), looked up
// by name. Memory handed to the core comes from its own allocator (dovo_img_buffer_new).

final class _Buffer extends Struct {
  external Pointer<Uint8> ptr;
  @Size()
  external int len;
  @Size()
  external int cap;
}

final class _Pixels extends Struct {
  external Pointer<Uint8> ptr;
  @Size()
  external int len;
  @Size()
  external int cap;
  @Uint32()
  external int width;
  @Uint32()
  external int height;
  @Uint32()
  external int channels;
  @Uint32()
  external int frames;
}

typedef _Run = Int32 Function(Pointer<Void>, Pointer<Uint8>, Size, Pointer<Pointer<Void>>, Size, Pointer<Uint8>);
typedef _RunDart = int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Pointer<Void>>, int, Pointer<Uint8>);
typedef _RunBuffer = Int32 Function(Pointer<Void>, Pointer<Uint8>, Size, Pointer<Pointer<Void>>, Size, Pointer<_Buffer>);
typedef _RunBufferDart = int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Pointer<Void>>, int, Pointer<_Buffer>);
typedef _Preview = Int32 Function(Pointer<Void>, Pointer<Uint8>, Size, Pointer<Pointer<Void>>, Size, Uint64, Pointer<_Pixels>);
typedef _PreviewDart = int Function(Pointer<Void>, Pointer<Uint8>, int, Pointer<Pointer<Void>>, int, int, Pointer<_Pixels>);
typedef _Frames = Int32 Function(Pointer<Void>, Pointer<Void>, Uint32, Uint32, Uint64, Pointer<_Pixels>, Pointer<Uint32>);
typedef _FramesDart = int Function(Pointer<Void>, Pointer<Void>, int, int, int, Pointer<_Pixels>, Pointer<Uint32>);

/// The library the core is linked into: the app itself on iOS (and the Mac), libdovo_core.so on
/// Android; [path] another (the tests' host build).
DynamicLibrary _openCore(String? path) {
  if (path != null) return DynamicLibrary.open(path);
  if (Platform.isAndroid) return DynamicLibrary.open('libdovo_core.so');
  return DynamicLibrary.process();
}

final class _Core {
  _Core(DynamicLibrary l)
      : features = l.lookupFunction<Uint32 Function(), int Function()>('dovo_img_features'),
        cacheLimit = l.lookupFunction<Void Function(Uint64), void Function(int)>('dovo_img_cache_limit'),
        bufferNew = l.lookupFunction<_Buffer Function(Size), _Buffer Function(int)>('dovo_img_buffer_new'),
        bufferFree = l.lookupFunction<Void Function(_Buffer), void Function(_Buffer)>('dovo_buffer_free'),
        pixelsFree = l.lookupFunction<Void Function(_Pixels), void Function(_Pixels)>('dovo_img_pixels_free'),
        openPath = l.lookupFunction<Pointer<Void> Function(Pointer<Uint8>, Pointer<Int32>), Pointer<Void> Function(Pointer<Uint8>, Pointer<Int32>)>('dovo_img_open_path'),
        openMemory = l.lookupFunction<Pointer<Void> Function(Pointer<Uint8>, Size, Pointer<Int32>), Pointer<Void> Function(Pointer<Uint8>, int, Pointer<Int32>)>(
            'dovo_img_open_memory'),
        sourceFree = l.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('dovo_img_source_free'),
        info = l.lookupFunction<_Buffer Function(Pointer<Void>), _Buffer Function(Pointer<Void>)>('dovo_img_info'),
        jobNew = l.lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>('dovo_img_job_new'),
        jobFree = l.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('dovo_img_job_free'),
        jobSetLimits = l.lookupFunction<Void Function(Pointer<Void>, Uint64, Uint64), void Function(Pointer<Void>, int, int)>('dovo_img_job_set_limits'),
        jobSetScratch = l.lookupFunction<Void Function(Pointer<Void>, Pointer<Uint8>), void Function(Pointer<Void>, Pointer<Uint8>)>('dovo_img_job_set_scratch'),
        jobCancel = l.lookupFunction<Void Function(Pointer<Void>), void Function(Pointer<Void>)>('dovo_img_job_cancel'),
        jobProgress = l.lookupFunction<Float Function(Pointer<Void>), double Function(Pointer<Void>)>('dovo_img_job_progress'),
        jobError = l.lookupFunction<Int32 Function(Pointer<Void>, Pointer<Uint8>, Size), int Function(Pointer<Void>, Pointer<Uint8>, int)>('dovo_img_job_error'),
        preview = l.lookupFunction<_Preview, _PreviewDart>('dovo_img_preview'),
        frames = l.lookupFunction<_Frames, _FramesDart>('dovo_img_frames'),
        run = l.lookupFunction<_Run, _RunDart>('dovo_img_run'),
        runToBuffer = l.lookupFunction<_RunBuffer, _RunBufferDart>('dovo_img_run_to_buffer'),
        subjectThings = l.lookupFunction<Int32 Function(Pointer<Void>, Pointer<_Pixels>, Uint32, Pointer<_Pixels>), int Function(Pointer<Void>, Pointer<_Pixels>, int, Pointer<_Pixels>)>(
            'dovo_img_subject_instances');

  /// Whether [l] holds the image engine.
  static bool available(DynamicLibrary l) => l.providesSymbol('dovo_img_features');

  final int Function() features;
  final void Function(int) cacheLimit;
  final _Buffer Function(int) bufferNew;
  final void Function(_Buffer) bufferFree;
  final void Function(_Pixels) pixelsFree;
  final Pointer<Void> Function(Pointer<Uint8>, Pointer<Int32>) openPath;
  final Pointer<Void> Function(Pointer<Uint8>, int, Pointer<Int32>) openMemory;
  final void Function(Pointer<Void>) sourceFree;
  final _Buffer Function(Pointer<Void>) info;
  final Pointer<Void> Function() jobNew;
  final void Function(Pointer<Void>) jobFree;
  final void Function(Pointer<Void>, int, int) jobSetLimits;
  final void Function(Pointer<Void>, Pointer<Uint8>) jobSetScratch;
  final void Function(Pointer<Void>) jobCancel;
  final double Function(Pointer<Void>) jobProgress;
  final int Function(Pointer<Void>, Pointer<Uint8>, int) jobError;
  final _PreviewDart preview;
  final _FramesDart frames;
  final _RunDart run;
  final _RunBufferDart runToBuffer;
  final int Function(Pointer<Void>, Pointer<_Pixels>, int, Pointer<_Pixels>) subjectThings;

  /// Runs [f] with [n] zeroed bytes from the core's allocator, released afterwards.
  T scratch<T>(int n, T Function(Pointer<Uint8> p) f) {
    final b = bufferNew(n == 0 ? 1 : n);
    if (b.ptr == nullptr) throw StateError('the core is out of memory');
    try {
      return f(b.ptr);
    } finally {
      bufferFree(b);
    }
  }

  /// Runs [f] with [bytes] copied into the core's memory.
  T withBytes<T>(List<int> bytes, T Function(Pointer<Uint8> p) f) => scratch(bytes.length, (p) {
        p.asTypedList(bytes.length).setAll(0, bytes);
        return f(p);
      });

  /// Runs [f] with [text] as a NUL-terminated UTF-8 string.
  T withText<T>(String text, T Function(Pointer<Uint8> p) f) => withBytes([...utf8.encode(text), 0], f);

  /// The bytes of a buffer the core handed over, copied; the buffer released.
  Uint8List take(_Buffer b) {
    try {
      return b.ptr == nullptr ? Uint8List(0) : Uint8List.fromList(b.ptr.asTypedList(b.len));
    } finally {
      bufferFree(b);
    }
  }

  /// The last result of [job] and its message.
  (int, String) error(Pointer<Void> job) => scratch(512, (p) {
        final code = jobError(job, p, 512);
        final bytes = p.asTypedList(512);
        final end = bytes.indexOf(0);
        return (code, utf8.decode(bytes.sublist(0, end < 0 ? 0 : end), allowMalformed: true));
      });
}
