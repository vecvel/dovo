// "Save rotated copy" of the photo viewer: the viewer's Rotate button only turns the photo on
// screen; this makes a new file that shows the same turn everywhere, and the original is never
// written (rule 27).
//
// A JPEG keeps every pixel and every tag: only its EXIF Orientation changes (the way iOS Photos
// stores a rotation), patched in place or added as a minimal Exif segment when the file has none.
// Any other format (or a JPEG whose Exif lacks the tag) is decoded, turned on a canvas and saved as
// PNG, capped at [photoRotatedCopyCap] px on the long side. Nothing is logged (rule 30).
//
// [saveRotatedCopyOf] runs the whole save (build, stage, import next to the original); the viewer's
// "Save rotated copy" and the Edit hub's "Rotate and save a copy" share it.

import 'dart:io' show Directory, File;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:danaview_library/danaview_library.dart' show DuplicatePolicy, ImportItemState, ImportService, ImportSource;
import 'package:flutter/foundation.dart';

import 'photo_viewer_entry.dart';

/// Longest side, in pixels, of a re-encoded (PNG) rotated copy.
const int photoRotatedCopyCap = 6144;

const List<int> _turnClockwise = [0, 6, 7, 8, 5, 2, 3, 4, 1];

/// The EXIF orientation (1–8) that shows a photo stored with [orientation] turned [quarterTurns]
/// more quarter turns clockwise.
int rotateExifOrientation(int orientation, int quarterTurns) {
  var o = orientation < 1 || orientation > 8 ? 1 : orientation;
  for (var i = 0; i < quarterTurns % 4; i++) {
    o = _turnClockwise[o];
  }
  return o;
}

/// A JPEG's Exif segment: where its TIFF header starts and where the segment ends.
({int tiff, int end})? _exifSegment(Uint8List b) {
  if (b.length < 4 || b[0] != 0xFF || b[1] != 0xD8) return null;
  var o = 2;
  while (o + 4 <= b.length) {
    if (b[o] != 0xFF) return null;
    final marker = b[o + 1];
    if (marker == 0xFF) {
      o++;
      continue;
    }
    if (marker == 0xDA || marker == 0xD9) return null;
    final len = (b[o + 2] << 8) | b[o + 3];
    if (len < 2 || o + 2 + len > b.length) return null;
    if (marker == 0xE1 &&
        len >= 16 &&
        b[o + 4] == 0x45 && // E
        b[o + 5] == 0x78 && // x
        b[o + 6] == 0x69 && // i
        b[o + 7] == 0x66 && // f
        b[o + 8] == 0 &&
        b[o + 9] == 0) {
      return (tiff: o + 10, end: o + 2 + len);
    }
    o += 2 + len;
  }
  return null;
}

/// Byte offset of IFD0's Orientation value, or null when the TIFF header has no such tag.
({int at, Endian endian})? _orientationSlot(Uint8List b, int tiff, int end) {
  if (tiff + 8 > end) return null;
  final Endian endian;
  if (b[tiff] == 0x49 && b[tiff + 1] == 0x49) {
    endian = Endian.little;
  } else if (b[tiff] == 0x4D && b[tiff + 1] == 0x4D) {
    endian = Endian.big;
  } else {
    return null;
  }
  final data = ByteData.sublistView(b);
  final ifd = tiff + data.getUint32(tiff + 4, endian);
  if (ifd + 2 > end) return null;
  final count = data.getUint16(ifd, endian);
  for (var i = 0; i < count && i < 512; i++) {
    final entry = ifd + 2 + i * 12;
    if (entry + 12 > end) return null;
    if (data.getUint16(entry, endian) != 0x0112) continue;
    if (data.getUint16(entry + 2, endian) != 3) return null; // not a SHORT
    return (at: entry + 8, endian: endian);
  }
  return null;
}

/// The EXIF orientation of a JPEG (1 when it has none or isn't a JPEG).
int jpegOrientation(Uint8List bytes) {
  final seg = _exifSegment(bytes);
  if (seg == null) return 1;
  final slot = _orientationSlot(bytes, seg.tiff, seg.end);
  if (slot == null) return 1;
  final o = ByteData.sublistView(bytes).getUint16(slot.at, slot.endian);
  return o >= 1 && o <= 8 ? o : 1;
}

/// A copy of [bytes] (a JPEG) with its EXIF orientation set to [orientation], or null when it
/// can't be done without re-encoding (not a JPEG, or an Exif segment without the tag).
Uint8List? jpegWithOrientation(Uint8List bytes, int orientation) {
  if (bytes.length < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8) return null;
  final seg = _exifSegment(bytes);
  if (seg != null) {
    final slot = _orientationSlot(bytes, seg.tiff, seg.end);
    if (slot == null) return null;
    final out = Uint8List.fromList(bytes);
    ByteData.sublistView(out).setUint16(slot.at, orientation, slot.endian);
    return out;
  }
  // No Exif: add a minimal segment after SOI (and after a JFIF APP0, which must come first).
  var at = 2;
  if (bytes.length >= 6 && bytes[2] == 0xFF && bytes[3] == 0xE0) at = 4 + ((bytes[4] << 8) | bytes[5]);
  if (at > bytes.length) return null;
  const tiffLength = 26;
  const segmentLength = 2 + 6 + tiffLength;
  final app1 = <int>[
    0xFF, 0xE1, segmentLength >> 8, segmentLength & 0xFF, //
    0x45, 0x78, 0x69, 0x66, 0, 0, // "Exif\0\0"
    0x4D, 0x4D, 0x00, 0x2A, 0, 0, 0, 8, // big-endian TIFF, IFD0 at 8
    0, 1, // one entry
    0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, orientation, 0, 0, // Orientation, SHORT, 1
    0, 0, 0, 0, // no next IFD
  ];
  return Uint8List.fromList([...bytes.sublist(0, at), ...app1, ...bytes.sublist(at)]);
}

/// "beach rotated.jpg" from "beach.jpg"; [png] forces the PNG extension.
String rotatedCopyName(String name, {required bool png}) {
  var base = name.trim().isEmpty ? 'Photo' : name.trim();
  final dot = base.lastIndexOf('.');
  final ext = dot > 0 ? base.substring(dot + 1) : '';
  if (dot > 0) base = base.substring(0, dot);
  final keep = !png && ext.isNotEmpty ? ext : 'png';
  return '$base rotated.$keep';
}

/// A rotated copy's bytes, name and type.
typedef RotatedCopy = ({Uint8List bytes, String name, String mime});

/// Builds the rotated copy of [entry]'s file turned [quarterTurns] clockwise; null when the file
/// can't be read or decoded.
Future<RotatedCopy?> buildRotatedCopy(PhotoViewerEntry entry, int quarterTurns) async {
  final path = entry.filePath;
  if (path == null || quarterTurns % 4 == 0) return null;
  final Uint8List source;
  try {
    source = await File(path).readAsBytes();
  } on Object {
    return null;
  }
  final name = entry.item.name.isEmpty ? path.split(RegExp(r'[/\\]')).last : entry.item.name;
  final jpeg = jpegWithOrientation(source, rotateExifOrientation(jpegOrientation(source), quarterTurns));
  if (jpeg != null) return (bytes: jpeg, name: rotatedCopyName(name, png: false), mime: 'image/jpeg');
  final png = await _reencodeRotated(source, quarterTurns);
  if (png == null) return null;
  return (bytes: png, name: rotatedCopyName(name, png: true), mime: 'image/png');
}

Future<Uint8List?> _reencodeRotated(Uint8List source, int quarterTurns) async {
  ui.Image? image;
  ui.Image? turned;
  try {
    final descriptor = await ui.ImageDescriptor.encoded(await ui.ImmutableBuffer.fromUint8List(source));
    final longest = descriptor.width > descriptor.height ? descriptor.width : descriptor.height;
    final shrink = longest > photoRotatedCopyCap;
    final codec = await descriptor.instantiateCodec(
      targetWidth: shrink && descriptor.width >= descriptor.height ? photoRotatedCopyCap : null,
      targetHeight: shrink && descriptor.height > descriptor.width ? photoRotatedCopyCap : null,
    );
    image = (await codec.getNextFrame()).image;
    codec.dispose();
    descriptor.dispose();
    final turns = quarterTurns % 4;
    final w = image.width.toDouble(), h = image.height.toDouble();
    final outW = turns.isOdd ? h : w, outH = turns.isOdd ? w : h;
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder)
      ..translate(outW / 2, outH / 2)
      ..rotate(turns * 1.5707963267948966)
      ..translate(-w / 2, -h / 2)
      ..drawImage(image, ui.Offset.zero, ui.Paint()..filterQuality = ui.FilterQuality.high);
    final picture = recorder.endRecording();
    turned = await picture.toImage(outW.round(), outH.round());
    picture.dispose();
    final data = await turned.toByteData(format: ui.ImageByteFormat.png);
    return data?.buffer.asUint8List();
  } on Object {
    return null;
  } finally {
    image?.dispose();
    turned?.dispose();
  }
}

/// Writes [copy] into a new temp folder and returns the file (the import moves it away).
Future<File> writeRotatedCopy(RotatedCopy copy) async {
  final dir = await Directory.systemTemp.createTemp('danaview_rotated_');
  final file = File('${dir.path}/${copy.name}');
  await file.writeAsBytes(copy.bytes, flush: true);
  return file;
}


/// How [saveRotatedCopyOf] ended.
enum RotatedCopyOutcome {
  /// The copy is in the library.
  saved,

  /// The file couldn't be read or decoded.
  notMade,

  /// The import failed.
  notSaved,
}

/// Saves a copy of [entry] turned [quarterTurns] clockwise through [imports]: next to the original
/// (a Danaview photo) or in Imported, a name clash keeping both; the original never changes.
Future<RotatedCopyOutcome> saveRotatedCopyOf(ImportService imports, PhotoViewerEntry entry, int quarterTurns) async {
  try {
    final copy = await buildRotatedCopy(entry, quarterTurns);
    if (copy == null) return RotatedCopyOutcome.notMade;
    final file = await writeRotatedCopy(copy);
    final item = await imports.result(imports.enqueue(
      ImportSource.file(file.path, displayName: copy.name, mime: copy.mime, stagedCopy: true),
      target: entry.item.folderId,
      duplicates: DuplicatePolicy.keepBoth,
    ));
    return item.state == ImportItemState.done ? RotatedCopyOutcome.saved : RotatedCopyOutcome.notSaved;
  } on Object {
    return RotatedCopyOutcome.notSaved;
  }
}
