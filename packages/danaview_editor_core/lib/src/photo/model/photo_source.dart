// OWNER: VED-02
//
// What a `.dnphoto` recipe edits (ARCH v1.2 §5.7, V2-09, V2-34): a typed reference, never a raw
// path. `library` names a Danaview folder entry (`fe_…`, resolved through `danaview-library://`
// by the app root); `media` names a v1.1 pool asset (a managed copy or a reference made by the
// v1.1 import policy, D-13) by its `MediaId`. A reference kind written by a newer app is kept
// verbatim ([UnknownPhotoRef]) so the recipe still opens (the editor treats it as a missing source
// and offers the v1.1 relink flow).

import 'package:meta/meta.dart';

import '../../ids/ids.dart';
import 'photo_json.dart';

/// A typed reference to the original photo.
@immutable
sealed class PhotoSourceRef {
  const PhotoSourceRef({this.extra = emptyPhotoJson});

  /// Unknown keys of the `ref` object, kept on round trip.
  final PhotoJson extra;

  /// The `kind` string written for this reference.
  String get kind;
}

/// A Danaview folder entry (`fe_…`, V2-09).
final class LibraryPhotoRef extends PhotoSourceRef {
  /// Creates the reference.
  const LibraryPhotoRef(this.entryId, {super.extra});

  /// `kind` value.
  static const String kindName = 'library';

  /// Prefix every library entry id carries.
  static const String entryPrefix = 'fe_';

  /// The folder entry id.
  final String entryId;

  @override
  String get kind => kindName;

  @override
  bool operator ==(Object other) => other is LibraryPhotoRef && other.entryId == entryId && photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode => Object.hash(kindName, entryId, photoJsonHash(extra));

  @override
  String toString() => 'LibraryPhotoRef($entryId)';
}

/// A v1.1 media-pool asset (managed copy or reference, V2-34).
final class MediaPhotoRef extends PhotoSourceRef {
  /// Creates the reference.
  const MediaPhotoRef(this.mediaId, {super.extra});

  /// `kind` value.
  static const String kindName = 'media';

  /// The pool asset id (`md_…`).
  final MediaId mediaId;

  @override
  String get kind => kindName;

  @override
  bool operator ==(Object other) => other is MediaPhotoRef && other.mediaId == mediaId && photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode => Object.hash(kindName, mediaId, photoJsonHash(extra));

  @override
  String toString() => 'MediaPhotoRef($mediaId)';
}

/// A reference this build does not understand (a newer kind, or a malformed one), kept verbatim.
final class UnknownPhotoRef extends PhotoSourceRef {
  /// Creates the reference from the whole `ref` value as read.
  UnknownPhotoRef(Object? raw) : raw = frozenPhotoJsonValue(raw);

  /// The `ref` value exactly as read.
  final Object? raw;

  @override
  String get kind => raw is Map && (raw as Map)['kind'] is String ? (raw as Map)['kind'] as String : '';

  @override
  bool operator ==(Object other) => other is UnknownPhotoRef && photoJsonEquality.equals(other.raw, raw);

  @override
  int get hashCode => photoJsonHash(raw);

  @override
  String toString() => 'UnknownPhotoRef($kind)';
}

/// The colour gamut the source was decoded in (the still pipeline works in it, VED-04).
enum PhotoGamut {
  /// sRGB / Rec. 709 primaries (the default).
  srgb,

  /// Display P3.
  p3,

  /// Rec. 2020 (wide-gamut and HDR sources, tone-mapped for display).
  rec2020,
}

/// The original photo of a recipe and its fingerprint (ARCH v1.2 §5.7).
@immutable
final class PhotoSource {
  /// Creates a source. [width] and [height] are the decoded pixel size before orientation (0 when
  /// unknown); [orientation] is the EXIF orientation 1–8.
  const PhotoSource({
    required this.ref,
    this.quickHash = '',
    this.width = 0,
    this.height = 0,
    this.orientation = 1,
    this.gamut = PhotoGamut.srgb,
    this.extra = emptyPhotoJson,
  });

  /// The typed reference.
  final PhotoSourceRef ref;

  /// `quickHash` of the original (v1.1 ARCH §6.8), `''` when unknown; a mismatch means the file
  /// changed and the relink flow runs.
  final String quickHash;

  /// Stored pixel width (0 = unknown).
  final int width;

  /// Stored pixel height (0 = unknown).
  final int height;

  /// EXIF orientation, 1–8.
  final int orientation;

  /// Source gamut.
  final PhotoGamut gamut;

  /// Unknown keys of the `source` object, kept on round trip.
  final PhotoJson extra;

  /// Whether the orientation swaps width and height (EXIF 5–8).
  bool get swapsAxes => orientation >= 5 && orientation <= 8;

  /// Displayed width after orientation.
  int get orientedWidth => swapsAxes ? height : width;

  /// Displayed height after orientation.
  int get orientedHeight => swapsAxes ? width : height;

  /// A copy with the given fields replaced.
  PhotoSource copyWith({
    PhotoSourceRef? ref,
    String? quickHash,
    int? width,
    int? height,
    int? orientation,
    PhotoGamut? gamut,
    PhotoJson? extra,
  }) =>
      PhotoSource(
        ref: ref ?? this.ref,
        quickHash: quickHash ?? this.quickHash,
        width: width ?? this.width,
        height: height ?? this.height,
        orientation: orientation ?? this.orientation,
        gamut: gamut ?? this.gamut,
        extra: extra ?? this.extra,
      );

  @override
  bool operator ==(Object other) =>
      other is PhotoSource &&
      other.ref == ref &&
      other.quickHash == quickHash &&
      other.width == width &&
      other.height == height &&
      other.orientation == orientation &&
      other.gamut == gamut &&
      photoJsonEquality.equals(other.extra, extra);

  @override
  int get hashCode => Object.hash(ref, quickHash, width, height, orientation, gamut, photoJsonHash(extra));

  @override
  String toString() => 'PhotoSource($ref, ${width}x$height, orient $orientation, ${gamut.name})';
}
