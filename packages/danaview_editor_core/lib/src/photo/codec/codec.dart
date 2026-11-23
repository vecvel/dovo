// OWNER: VED-02
//
// The public entry of lib/src/photo/codec/: the `.dnphoto` codec and migrations (ARCH v1.2 §5.7).
// `photo.dart` (INT-101) exports this file; the files of this directory are re-exported here.

/// The `.dnphoto` codec: header line, canonical body codec with repair on decode, whole documents
/// with D-12 classification and the photo format's (empty) migration chain.
library;

export 'photo_document.dart';
export 'photo_header.dart';
export 'photo_json_codec.dart';
