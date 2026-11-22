// OWNER: AIS-11
//
// The platform key store: SecureKeyStore over the Pigeon host API (pigeons/secure_keys_api.dart).
// Arguments are checked here first, so a bad account or secret never crosses the channel; native
// errors map to SecureKeyErrorCode. A missing plugin (desktop, tests without a mock) is
// notSupportedOnDevice.

import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter/services.dart';

import 'pigeon/secure_keys_api.g.dart';
import 'secure_key_store.dart';

/// [SecureKeyStore] backed by the iOS Keychain / Android Keystore through the plugin.
final class PlatformSecureKeyStore implements SecureKeyStore {
  /// A store talking to the plugin over [binaryMessenger] (the default messenger when null).
  PlatformSecureKeyStore({BinaryMessenger? binaryMessenger}) : _api = SecureKeysHostApi(binaryMessenger: binaryMessenger);

  /// A store over an explicit host API (tests).
  @visibleForTesting
  PlatformSecureKeyStore.withApi(SecureKeysHostApi api) : _api = api;

  final SecureKeysHostApi _api;

  @override
  Future<void> set(String account, Uint8List secret) {
    SecureKeyStore.checkAccount(account);
    SecureKeyStore.checkSecret(secret);
    return _guard(() => _api.set(account, secret));
  }

  @override
  Future<Uint8List?> get(String account) {
    SecureKeyStore.checkAccount(account);
    return _guard(() => _api.get(account));
  }

  @override
  Future<void> delete(String account) {
    SecureKeyStore.checkAccount(account);
    return _guard(() => _api.delete(account));
  }

  @override
  Future<List<SecureKeyInfo>> list() async {
    final infos = await _guard(_api.list);
    return [
      for (final m in infos)
        SecureKeyInfo(
          account: m.account,
          last4: m.last4,
          updatedAt: DateTime.fromMillisecondsSinceEpoch(m.updatedAtMs, isUtc: true),
        ),
    ]..sort((a, b) => a.account.compareTo(b.account));
  }

  @override
  Future<SecureKeyStoreStatus> status() async {
    final s = await _guard(_api.status);
    return switch (s) {
      SecureKeysStatusMsg.ok => SecureKeyStoreStatus.ok,
      SecureKeysStatusMsg.keysLost => SecureKeyStoreStatus.keysLost,
    };
  }

  static Future<T> _guard<T>(Future<T> Function() call) async {
    try {
      return await call();
    } on PlatformException catch (e) {
      throw SecureKeyStoreException(errorCodeOf(e.code), e.message);
    } on MissingPluginException {
      throw const SecureKeyStoreException(SecureKeyErrorCode.notSupportedOnDevice, 'the key store plugin is not registered');
    }
  }

  /// The [SecureKeyErrorCode] of a native error code (Pigeon's `channel-error`, raised when the
  /// host API is not registered, is [SecureKeyErrorCode.notSupportedOnDevice]).
  @visibleForTesting
  static SecureKeyErrorCode errorCodeOf(String code) => switch (code) {
        'invalidArgument' => SecureKeyErrorCode.invalidArgument,
        'locked' => SecureKeyErrorCode.locked,
        'keysLost' => SecureKeyErrorCode.keysLost,
        'notSupportedOnDevice' || 'channel-error' => SecureKeyErrorCode.notSupportedOnDevice,
        _ => SecureKeyErrorCode.internal,
      };
}
