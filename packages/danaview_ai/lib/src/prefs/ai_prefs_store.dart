// OWNER: AIS-43
//
// AiPrefsStore: the preferences port of the AI layer (AI_STUDIO_PLAN D-45, D-49; ARCH v1.2 V2-20).
// The switch (`ai.enabled`) and the usage ledger (`ai.usage.<provider>.<yyyymm>`) live here. The
// app root adapts SharedPreferences to it (AIS-37); tests use InMemoryAiPrefsStore (testing.dart).

/// Small key-value preferences: synchronous reads, asynchronous writes (the SharedPreferences
/// shape). Values are never captions, prompts, keys or file names (rule 30).
abstract interface class AiPrefsStore {
  /// The bool under [key], or null.
  bool? getBool(String key);

  /// Stores [value] under [key].
  Future<void> setBool(String key, bool value);

  /// The string under [key], or null.
  String? getString(String key);

  /// Stores [value] under [key].
  Future<void> setString(String key, String value);

  /// Removes [key].
  Future<void> remove(String key);

  /// Every stored key.
  Set<String> keys();
}
