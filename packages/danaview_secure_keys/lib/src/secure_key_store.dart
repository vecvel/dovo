// OWNER: AIS-11
//
// The key store contract of danaview_secure_keys (AIS plan D-46): provider API keys saved per
// account (a provider id), read back only by the transport at send time, listed without their
// secrets. Implementations: PlatformSecureKeyStore (Keychain / Keystore, the Pigeon host API) and
// InMemorySecureKeyStore (tests). Nothing here logs; exceptions never carry an account or a secret.

import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/services.dart' show BinaryMessenger;

import 'platform_secure_key_store.dart';

/// Whether the saved keys can still be read.
enum SecureKeyStoreStatus {
  /// The store is usable (it may be empty).
  ok,

  /// The saved keys can never be read again (Android: the Keystore wrapping key was deleted or
  /// permanently invalidated). The store has already been wiped; ask the user to add the keys
  /// again. Reported once: afterwards the status is [ok] again.
  keysLost,
}

/// Why a key store call failed.
enum SecureKeyErrorCode {
  /// The account or the secret is not acceptable (see [SecureKeyStore.isValidAccount] and
  /// [SecureKeyStore.maxSecretBytes]).
  invalidArgument,

  /// The device is locked, so the store cannot be read yet (iOS keys are
  /// `WhenUnlockedThisDeviceOnly`). Try again after the user unlocks the device.
  locked,

  /// The saved keys can never be read again; the store has been wiped (see
  /// [SecureKeyStoreStatus.keysLost]).
  keysLost,

  /// There is no key store on this platform (desktop, web, or the plugin is not registered).
  notSupportedOnDevice,

  /// Any other platform error.
  internal,
}

/// A failed key store call. Its message never contains an account or a secret (rule 30).
final class SecureKeyStoreException implements Exception {
  /// A failure with [code] and an optional debug [message].
  const SecureKeyStoreException(this.code, [this.message]);

  /// Why the call failed.
  final SecureKeyErrorCode code;

  /// Debug text (an OS status number at most), never shown to the user.
  final String? message;

  @override
  String toString() => message == null ? 'SecureKeyStoreException(${code.name})' : 'SecureKeyStoreException(${code.name}: $message)';
}

/// One saved key, without its secret.
final class SecureKeyInfo {
  /// A saved key of [account], saved last at [updatedAt].
  const SecureKeyInfo({required this.account, required this.last4, required this.updatedAt});

  /// The provider id the key was saved under.
  final String account;

  /// The last four characters of the key (see [secureKeyLast4]); empty for a short key.
  final String last4;

  /// When the key was last saved (UTC).
  final DateTime updatedAt;

  @override
  bool operator ==(Object other) =>
      other is SecureKeyInfo && other.account == account && other.last4 == last4 && other.updatedAt == updatedAt;

  @override
  int get hashCode => Object.hash(account, last4, updatedAt);

  // The account is a provider id; last4 is left out so a stray log of this object shows no key text.
  @override
  String toString() => 'SecureKeyInfo($account, updated ${updatedAt.toIso8601String()})';
}

/// The provider key store: Keychain on iOS, a Keystore-wrapped file outside backups on Android.
///
/// Secrets are the UTF-8 bytes of an API key. Callers should clear buffers they no longer need
/// (`fillRange(0, length, 0)`); [SecureKeyStoreUse.useSecret] and [SecureKeyStoreUse.setText] do it
/// for them.
abstract interface class SecureKeyStore {
  /// The platform key store over the plugin's Pigeon host API.
  factory SecureKeyStore({BinaryMessenger? binaryMessenger}) = PlatformSecureKeyStore;

  /// The longest accepted secret, in bytes.
  static const int maxSecretBytes = 4096;

  /// The longest accepted account (provider id).
  static const int maxAccountLength = 64;

  static final RegExp _account = RegExp(r'^[a-z0-9._-]{1,64}$');

  /// Whether [account] is a valid provider id: 1-64 characters of `[a-z0-9._-]`.
  static bool isValidAccount(String account) => _account.hasMatch(account);

  /// Throws [SecureKeyErrorCode.invalidArgument] unless [account] is valid.
  static void checkAccount(String account) {
    if (!isValidAccount(account)) {
      throw const SecureKeyStoreException(SecureKeyErrorCode.invalidArgument, 'account must be 1-64 characters of [a-z0-9._-]');
    }
  }

  /// Throws [SecureKeyErrorCode.invalidArgument] unless [secret] is 1-[maxSecretBytes] bytes.
  static void checkSecret(Uint8List secret) {
    if (secret.isEmpty || secret.length > maxSecretBytes) {
      throw const SecureKeyStoreException(SecureKeyErrorCode.invalidArgument, 'secret must be 1-$maxSecretBytes bytes');
    }
  }

  /// Saves (adds or replaces) the secret of [account]. The store keeps its own copy; [secret] is
  /// not modified.
  Future<void> set(String account, Uint8List secret);

  /// The secret of [account] as a writable buffer of its own, or null when none is saved. Clear it
  /// after use.
  Future<Uint8List?> get(String account);

  /// Removes the secret of [account]; removing a missing key is not an error.
  Future<void> delete(String account);

  /// Every saved key without its secret, sorted by account.
  Future<List<SecureKeyInfo>> list();

  /// Whether the saved keys can still be read.
  Future<SecureKeyStoreStatus> status();
}

/// Calls that clear the secret buffers they handle.
extension SecureKeyStoreUse on SecureKeyStore {
  /// Reads the secret of [account], passes it to [use] and clears it afterwards (also when [use]
  /// throws). Returns null without calling [use] when no key is saved. [use] must not keep the
  /// buffer.
  Future<T?> useSecret<T>(String account, FutureOr<T> Function(Uint8List secret) use) async {
    final secret = await get(account);
    if (secret == null) return null;
    try {
      return await use(secret);
    } finally {
      secret.fillRange(0, secret.length, 0);
    }
  }

  /// Saves [key] (an API key as text) for [account], clearing the encoded copy afterwards.
  Future<void> setText(String account, String key) async {
    final bytes = Uint8List.fromList(utf8.encode(key));
    try {
      await set(account, bytes);
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }
}

/// The `last4` of a secret, the same rule as the native stores: the last four characters (Unicode
/// scalar values) of its UTF-8 text when the text has at least eight, else the empty string, so a
/// short secret is never half revealed. Malformed UTF-8 decodes with replacement characters.
String secureKeyLast4(Uint8List secret) {
  final runes = utf8.decode(secret, allowMalformed: true).runes.toList(growable: false);
  if (runes.length < 8) return '';
  return String.fromCharCodes(runes.sublist(runes.length - 4));
}
