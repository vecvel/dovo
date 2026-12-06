// The image engine (ENGINE_TODO §3D): picture files opened and described without decoding,
// previewed, and saved through chains of operations by the core's image crate. This is the
// contract; the device engine is in lib/src/bridge/image/ (the app root makes it), the fake for
// widget tests in lib/src/fake/. Work runs off the UI isolate; an [ImageTask] follows and stops it.

import 'dart:async';
import 'dart:typed_data';

import 'image_chain.dart';

/// Opens, describes, previews and saves pictures.
///
/// See ARCH §12.8.
abstract interface class ImageEngine {
  /// What the platform adds to the core on this device.
  ImageFeatures get features;

  /// Opens the picture file at [path]; throws [ImageEngineException] when it can't be read or
  /// isn't a picture the engine knows. Release it with [close].
  Future<ImageSource> open(String path);

  /// Opens a picture file's [bytes].
  Future<ImageSource> openBytes(Uint8List bytes);

  /// Releases [source]; it can't be used afterwards.
  void close(ImageSource source);

  /// The chain's result at most [maxPixels] large, as RGBA (straight alpha) in the picture's own
  /// colour space; the chain's output is ignored (an animation's first frame).
  Future<ImagePixels> preview(ImageChain chain, List<ImageSource> inputs, {int maxPixels = 1 << 20, ImageTask? task});

  /// Frames [first] .. (at most [count]) of an animated GIF, PNG or WebP, each fitted into
  /// [maxPixels] (0: full size).
  Future<List<ImageFrame>> frames(ImageSource source, {int first = 0, int count = 1, int maxPixels = 0, ImageTask? task});

  /// Runs the chain and saves it as its output says into [path]. A chain that saves one file per
  /// frame needs `{n}` in [path], replaced by each frame's number from 1.
  Future<void> save(ImageChain chain, List<ImageSource> inputs, String path, {ImageTask? task});

  /// Runs a chain that saves one file and gives the file's bytes.
  Future<Uint8List> encode(ImageChain chain, List<ImageSource> inputs, {ImageTask? task});

  /// The subject of [picture] (RGBA, straight alpha) as gray mattes of its size: all of the
  /// subject first, then each thing in front of the photo (a person, an animal, an object) on its
  /// own, so a tap can keep some of them ([ImageFeatures.things]). With [keepText] the text near
  /// the subject is part of all of it, and each block of text follows as a thing of its own
  /// ([ImageFeatures.findText]).
  Future<List<ImagePixels>> subjectThings(ImagePixels picture, {bool keepText = false, ImageTask? task});

  /// The bytes the engine may keep of pictures reused while a chain is edited (layers, subject
  /// mattes); 0 empties it.
  void setCacheLimit(int bytes);
}

/// What the platform adds to the core.
///
/// See ARCH §12.8.
final class ImageFeatures {
  /// The features named.
  const ImageFeatures({
    this.readHeif = false,
    this.writeHeic = false,
    this.subject = false,
    this.text = false,
    this.things = false,
    this.findText = false,
  });

  /// From the core's feature bits.
  factory ImageFeatures.fromBits(int bits) => ImageFeatures(
      readHeif: bits & 1 != 0,
      writeHeic: bits & 2 != 0,
      subject: bits & 4 != 0,
      text: bits & 8 != 0,
      things: bits & 16 != 0,
      findText: bits & 32 != 0);

  /// The core alone.
  static const none = ImageFeatures();

  /// Reading HEIC/HEIF pictures.
  final bool readHeif;

  /// Saving as [ImageFileFormat.heic].
  final bool writeHeic;

  /// [ImageSubject].
  final bool subject;

  /// [ImageText].
  final bool text;

  /// [ImageEngine.subjectThings].
  final bool things;

  /// [ImageSubject.keepText] and `keepText` of [ImageEngine.subjectThings].
  final bool findText;
}

/// An open picture file.
///
/// See ARCH §12.8.
final class ImageSource {
  /// The engine's [handle] of a file it describes as [info].
  ImageSource(this.handle, this.info);

  /// The engine's handle.
  final int handle;

  /// What the file says about itself.
  final ImageFileInfo info;
}

/// What a picture file says about itself.
///
/// See ARCH §12.8.
final class ImageFileInfo {
  /// A description.
  const ImageFileInfo({
    required this.format,
    required this.width,
    required this.height,
    this.orientation = 1,
    this.frames = 1,
    this.animated = false,
    this.loops,
    this.duration = Duration.zero,
    this.hasAlpha,
    this.bits,
    this.bytes = 0,
    this.hasProfile = false,
    this.hasExif = false,
    this.hasXmp = false,
    this.hasLocation = false,
    this.profile,
    this.make,
    this.model,
    this.taken,
  });

  /// From the engine's JSON description.
  factory ImageFileInfo.fromJson(Map<String, Object?> j) => ImageFileInfo(
        format: j['format'] as String? ?? '',
        width: j['width'] as int? ?? 0,
        height: j['height'] as int? ?? 0,
        orientation: j['orientation'] as int? ?? 1,
        frames: j['frames'] as int? ?? 1,
        animated: j['animated'] as bool? ?? false,
        loops: j['loops'] as int?,
        duration: Duration(milliseconds: j['durationMs'] as int? ?? 0),
        hasAlpha: j['hasAlpha'] as bool?,
        bits: j['bits'] as int?,
        bytes: j['bytes'] as int? ?? 0,
        hasProfile: j['hasProfile'] as bool? ?? false,
        hasExif: j['hasExif'] as bool? ?? false,
        hasXmp: j['hasXmp'] as bool? ?? false,
        hasLocation: j['hasLocation'] as bool? ?? false,
        profile: j['profile'] as String?,
        make: j['make'] as String?,
        model: j['model'] as String?,
        taken: j['taken'] as String?,
      );

  /// jpeg, png, apng, gif, webp, bmp, tiff, ico, heif, avif.
  final String format;

  /// As stored, before [orientation] turns it.
  final int width;

  /// As stored, before [orientation] turns it.
  final int height;

  /// EXIF orientation, 1-8.
  final int orientation;

  /// An animation's frames, a TIFF's pages, an icon's sizes (1 for a still).
  final int frames;
  /// Whether the frames are an animation.
  final bool animated;

  /// Times an animation plays after the first (0: forever); null: once.
  final int? loops;
  /// An animation's length.
  final Duration duration;

  /// Whether the main picture has alpha, when the file says.
  final bool? hasAlpha;

  /// Bits per sample, when the file says.
  final int? bits;

  /// The file's size.
  final int bytes;

  /// Whether it has a colour profile.
  final bool hasProfile;

  /// Whether it has EXIF metadata.
  final bool hasExif;

  /// Whether it has XMP metadata.
  final bool hasXmp;

  /// Whether its metadata says where it was taken.
  final bool hasLocation;

  /// The colour profile's name.
  final String? profile;

  /// The camera's maker.
  final String? make;

  /// The camera.
  final String? model;

  /// When it was taken (`YYYY:MM:DD HH:MM:SS`, as stored).
  final String? taken;

  bool get _turned => orientation >= 5;

  /// The width it is shown at, upright.
  int get displayWidth => _turned ? height : width;

  /// The height it is shown at, upright.
  int get displayHeight => _turned ? width : height;
}

/// Packed 8-bit samples: [channels] 1 (gray) or 4 (RGBA, straight alpha).
///
/// See ARCH §12.8.
final class ImagePixels {
  /// [bytes] of a [width] x [height] picture.
  const ImagePixels(this.width, this.height, this.channels, this.bytes);

  /// Width.
  final int width;

  /// Height.
  final int height;

  /// Samples per pixel.
  final int channels;

  /// Row after row, tightly packed.
  final Uint8List bytes;
}

/// A frame of an animation, and how long it shows.
///
/// See ARCH §12.8.
final class ImageFrame {
  /// [pixels] shown for [delay].
  const ImageFrame(this.pixels, this.delay);

  /// The frame as shown (the animation's canvas).
  final ImagePixels pixels;

  /// How long it shows.
  final Duration delay;
}

/// Follows a piece of work: its progress, and a way to stop it.
///
/// See ARCH §12.8.
final class ImageTask {
  final _progress = StreamController<double>.broadcast(sync: true);
  void Function()? _stop;
  bool _cancelled = false;
  double _latest = 0;

  /// The share done, 0 to 1, as it changes.
  Stream<double> get progress => _progress.stream;

  /// The last share reported.
  double get latest => _latest;

  /// Whether [cancel] was called.
  bool get isCancelled => _cancelled;

  /// Stops the work: it ends with an [ImageEngineException] of [ImageErrorCode.cancelled].
  void cancel() {
    if (_cancelled) return;
    _cancelled = true;
    _stop?.call();
  }

  /// For engines: the work started; [stop] stops it.
  void attach(void Function() stop) {
    _stop = stop;
    if (_cancelled) stop();
  }

  /// For engines: the work reports [share] done.
  void report(double share) {
    if (share == _latest) return;
    _latest = share;
    _progress.add(share);
  }

  /// For engines: the work ended.
  void detach() => _stop = null;
}

/// Why the engine failed (the core's result codes, in order).
///
/// See ARCH §12.8.
enum ImageErrorCode {
  /// No failure.
  ok,

  /// The chain can't be read, or asks for something its inputs don't have.
  chain,

  /// An input is damaged or isn't a picture.
  invalid,

  /// A format or feature this engine (or device) doesn't have.
  unsupported,

  /// Larger than the limits allow.
  tooLarge,

  /// Stopped by its task.
  cancelled,

  /// A file couldn't be read or written.
  io,

  /// The system failed at HEIC, subjects or text.
  platform,

  /// A fault in the engine's own code.
  fault,

  /// A closed source or an argument out of range.
  argument;

  /// The code of the core's result [code].
  static ImageErrorCode of(int code) => code >= 0 && code < values.length ? values[code] : fault;
}

/// A failure of the image engine.
///
/// See ARCH §12.8.
final class ImageEngineException implements Exception {
  /// A failure of kind [code].
  const ImageEngineException(this.code, this.message);

  /// Its kind.
  final ImageErrorCode code;

  /// What failed, in English (for logs).
  final String message;

  @override
  String toString() => 'ImageEngineException(${code.name}: $message)';
}
