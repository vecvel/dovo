// OWNER: AIS-11
//
// danaview_secure_keys: the AI Studio provider key store (AIS plan D-46). Only the app root imports
// this library (rule 11); it adapts SecureKeyStore to danaview_ai's AiKeyStore port (AIS-37).

/// Provider API keys in the iOS Keychain or behind an Android Keystore key, never in backups.
library;

export 'src/in_memory_secure_key_store.dart' show InMemorySecureKeyStore;
export 'src/platform_secure_key_store.dart' show PlatformSecureKeyStore;
export 'src/secure_key_store.dart'
    show SecureKeyErrorCode, SecureKeyInfo, SecureKeyStore, SecureKeyStoreException, SecureKeyStoreStatus, SecureKeyStoreUse, secureKeyLast4;
