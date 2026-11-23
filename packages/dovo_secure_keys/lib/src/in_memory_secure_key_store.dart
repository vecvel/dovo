// OWNER: AIS-11
//
// An in-memory SecureKeyStore for tests of the code above the plugin (the AiKeyStore adapter,
// settings UI). It follows the native contract: the same argument checks, last4 rule and sort
// order, copies in and out, keysLost reported once after a simulated loss, and `locked` while the
// simulated device is locked. Replaced or deleted secrets are cleared.

import 'dart:typed_data';

import 'secure_key_store.dart';

/// A [SecureKeyStore] that keeps keys in memory (tests only; nothing is persisted).
final class InMemorySecureKeyStore implements SecureKeyStore {
  /// An empty store whose save times come from [clock] (`DateTime.now` by default).
  InMemorySecureKeyStore({DateTime Function()? clock}) : _clock = clock ?? DateTime.now;

  final DateTime Function() _clock;
  final Map<String, _Entry> _entries = {};
  bool _keysLost = false;

  /// While true, [get] and [list] throw [SecureKeyErrorCode.locked], as the iOS Keychain does for a
  /// locked device. Writes still fail the same way.
  bool locked = false;

  /// The number of saved keys.
  int get length => _entries.length;

  /// Simulates a lost wrapping key (Android Keystore key deleted or invalidated): every key is
  /// cleared and the next [status] reports [SecureKeyStoreStatus.keysLost] once.
  void simulateKeysLost() {
    for (final e in _entries.values) {
      e.clear();
    }
    _entries.clear();
    _keysLost = true;
  }

  void _checkUnlocked() {
    if (locked) throw const SecureKeyStoreException(SecureKeyErrorCode.locked, 'device locked');
  }

  @override
  Future<void> set(String account, Uint8List secret) async {
    SecureKeyStore.checkAccount(account);
    SecureKeyStore.checkSecret(secret);
    _checkUnlocked();
    _entries.remove(account)?.clear();
    _entries[account] = _Entry(Uint8List.fromList(secret), secureKeyLast4(secret), _clock().toUtc());
  }

  @override
  Future<Uint8List?> get(String account) async {
    SecureKeyStore.checkAccount(account);
    _checkUnlocked();
    final e = _entries[account];
    return e == null ? null : Uint8List.fromList(e.secret);
  }

  @override
  Future<void> delete(String account) async {
    SecureKeyStore.checkAccount(account);
    _checkUnlocked();
    _entries.remove(account)?.clear();
  }

  @override
  Future<List<SecureKeyInfo>> list() async {
    _checkUnlocked();
    final accounts = _entries.keys.toList()..sort();
    return [
      for (final a in accounts) SecureKeyInfo(account: a, last4: _entries[a]!.last4, updatedAt: _entries[a]!.updatedAt),
    ];
  }

  @override
  Future<SecureKeyStoreStatus> status() async {
    if (_keysLost) {
      _keysLost = false;
      return SecureKeyStoreStatus.keysLost;
    }
    return SecureKeyStoreStatus.ok;
  }
}

final class _Entry {
  _Entry(this.secret, this.last4, this.updatedAt);

  final Uint8List secret;
  final String last4;
  final DateTime updatedAt;

  void clear() => secret.fillRange(0, secret.length, 0);
}
