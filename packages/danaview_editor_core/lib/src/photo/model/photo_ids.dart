// OWNER: VED-02
//
// Photo recipe ids (ARCH v1.2 §5.7, V2-10): `ph_` plus base62 characters, like the v1.1 typed ids
// (ARCH §6.1). The id names the recipe's directory `<support>/danaview/editor/photos/<photoId>/`,
// so only the strict shape [PhotoId.isValid] accepts is ever used to build a path. Not to be
// confused with V2-09's `ph:<localIdentifier>` PhotoKit item ids (colon, not underscore).

import 'dart:math' as math;

const String _base62 = '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';

/// The id of one `.dnphoto` recipe.
extension type const PhotoId(String value) implements String {
  /// The id prefix.
  static const String prefix = 'ph_';

  /// Base62 characters a minted id carries after [prefix].
  static const int mintedLength = 12;

  static final RegExp _shape = RegExp(r'^ph_[0-9A-Za-z]{1,64}$');

  /// Whether [value] is a well-formed photo id (`ph_` + 1–64 base62 characters): safe as a
  /// directory name.
  static bool isValid(String value) => _shape.hasMatch(value);

  /// A new random id ([prefix] + [mintedLength] base62 characters). Pass `Random.secure()` in
  /// production and a seeded generator in tests.
  static PhotoId mint(math.Random random) {
    final b = StringBuffer(prefix);
    for (var i = 0; i < mintedLength; i++) {
      b.write(_base62[random.nextInt(_base62.length)]);
    }
    return PhotoId(b.toString());
  }
}

/// Prefix of local-adjustment mask ids (`mk_…`, ARCH v1.2 §5.7).
const String photoMaskIdPrefix = 'mk_';

/// A new random mask id (`mk_` + 12 base62 characters).
String mintPhotoMaskId(math.Random random) {
  final b = StringBuffer(photoMaskIdPrefix);
  for (var i = 0; i < 12; i++) {
    b.write(_base62[random.nextInt(_base62.length)]);
  }
  return b.toString();
}

/// Whether [value] is a well-formed mask id (`mk_` + 1–64 base62 characters).
bool isValidPhotoMaskId(String value) => RegExp(r'^mk_[0-9A-Za-z]{1,64}$').hasMatch(value);
