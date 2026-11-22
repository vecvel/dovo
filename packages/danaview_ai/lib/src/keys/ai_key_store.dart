// OWNER: AIS-43
//
// AiKeyStore: the provider key port of the AI layer (AI_STUDIO_PLAN D-46; ARCH v1.2 §7.4, V2-20,
// V2-202). The app root adapts danaview_secure_keys to it (lib/adapters/secure_key_store_adapter.dart,
// AIS-37, V2-24); tests use InMemoryAiKeyStore (testing.dart). Only AiClient reads a key, at send or
// probe time, and hands it to the transport; settings save, list and delete.

import 'package:danaview_ai_providers/danaview_ai_providers.dart';
import 'package:meta/meta.dart';

/// Whether the saved keys can still be read (D-46).
enum AiKeyStoreStatus {
  /// Usable (possibly empty).
  ok,

  /// The saved keys can never be read again and were wiped; settings shows "Add them again" (§3.9).
  keysLost,
}

/// Why a key store call failed.
enum AiKeyStoreErrorCode {
  /// The device is locked (iOS keys are `WhenUnlockedThisDeviceOnly`).
  locked,

  /// The saved keys can never be read again (see [AiKeyStoreStatus.keysLost]).
  keysLost,

  /// There is no key store on this platform (V2-21: AI Studio is iOS and Android only).
  notSupportedOnDevice,

  /// Any other failure.
  internal,
}

/// A failed key store call. Carries no provider key text (rule 30).
final class AiKeyStoreException implements Exception {
  /// Creates the failure.
  const AiKeyStoreException(this.code);

  /// Why.
  final AiKeyStoreErrorCode code;

  @override
  String toString() => 'AiKeyStoreException(${code.name})';
}

/// One saved key, without its secret.
@immutable
final class AiStoredKey {
  /// Creates the entry.
  const AiStoredKey({required this.provider, required this.last4, required this.updatedAt});

  /// The provider the key is for.
  final AiProviderId provider;

  /// The last four characters, for "key ending in …" (D-46).
  final String last4;

  /// When it was saved last (UTC).
  final DateTime updatedAt;

  @override
  bool operator ==(Object other) =>
      other is AiStoredKey && other.provider == provider && other.last4 == last4 && other.updatedAt == updatedAt;

  @override
  int get hashCode => Object.hash(provider, last4, updatedAt);

  // last4 is left out so a stray log shows no key text.
  @override
  String toString() => 'AiStoredKey(${provider.name}, updated ${updatedAt.toIso8601String()})';
}

/// The provider key store port (D-46). Implementations throw [AiKeyStoreException] on failure.
abstract interface class AiKeyStore {
  /// Saves [key] for [provider], replacing any earlier one. The caller may wipe [key] afterwards.
  Future<void> save(AiProviderId provider, ApiKey key);

  /// The key of [provider], or null. Read only by AiClient right before it sends or probes; the
  /// client wipes the returned key when done.
  Future<ApiKey?> read(AiProviderId provider);

  /// Removes the key of [provider]; nothing happens when there is none.
  Future<void> delete(AiProviderId provider);

  /// The saved keys, without secrets.
  Future<List<AiStoredKey>> list();

  /// Whether the store is usable or its keys were lost.
  Future<AiKeyStoreStatus> status();
}
