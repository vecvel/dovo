// OWNER: AIS-08
//
// ApiKey: a user's provider key in memory. Its toString is redacted, it has no JSON form, and the
// bytes can be wiped after use (AI_STUDIO_PLAN D-46, D-47; ARCH v1.2 §7.2 item 8).

import 'dart:convert';
import 'dart:typed_data';

/// A provider API key. Only the transport reads it ([reveal]), at send time, into one header.
///
/// `toString` never shows the key; there is deliberately no `toJson`, and equality is identity so
/// a key never ends up as a map key or in a set by value.
final class ApiKey {
  /// Wraps [value]. Throws [ArgumentError] (without the value) when it is empty or contains
  /// whitespace or control characters, which could split a header.
  factory ApiKey(String value) => ApiKey.fromBytes(Uint8List.fromList(utf8.encode(value)));

  /// Wraps a copy of [bytes] (UTF-8), e.g. from the key store. The caller may wipe its own copy.
  ApiKey.fromBytes(Uint8List bytes) : _bytes = Uint8List.fromList(bytes) {
    if (_bytes.isEmpty) throw ArgumentError('An API key must not be empty.', 'value');
    for (final b in _bytes) {
      if (b <= 0x20 || b == 0x7f) {
        _bytes.fillRange(0, _bytes.length, 0);
        throw ArgumentError('An API key must not contain spaces or control characters.', 'value');
      }
    }
  }

  final Uint8List _bytes;
  bool _wiped = false;

  /// Whether [wipe] has run.
  bool get isWiped => _wiped;

  /// The last four characters, for "key ending in …" (D-46). Empty after [wipe].
  String get last4 {
    if (_wiped) return '';
    final s = utf8.decode(_bytes);
    return s.length <= 4 ? s : s.substring(s.length - 4);
  }

  /// The secret, for the transport's key header only. Throws [StateError] after [wipe].
  String reveal() {
    if (_wiped) throw StateError('This API key was wiped.');
    return utf8.decode(_bytes);
  }

  /// Overwrites the key bytes with zeros (D-46: clear secrets after use where possible).
  void wipe() {
    _bytes.fillRange(0, _bytes.length, 0);
    _wiped = true;
  }

  @override
  String toString() => 'ApiKey(redacted)';
}
