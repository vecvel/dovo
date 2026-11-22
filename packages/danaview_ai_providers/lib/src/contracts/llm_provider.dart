// OWNER: AIS-08
//
// The LlmProvider interface: prepare, send, test key, list models (AI_STUDIO_PLAN D-48, §3.5).
// Adapters (AIS-09, AIS-10) implement it over HttpTransport; FakeLlmProvider implements it for tests.

import '../consent/provider_probe_consent.dart';
import '../consent/send_ticket.dart';
import '../transport/cancel_token.dart';
import 'ai_failure.dart';
import 'api_key.dart';
import 'capabilities.dart';
import 'llm_request.dart';
import 'llm_response.dart';
import 'model_info.dart';
import 'provider_id.dart';

/// The result of a key test (§3.7 d): valid with the models the key can use, or a typed failure.
sealed class KeyCheck {
  const KeyCheck();
}

/// The key works.
final class KeyValid extends KeyCheck {
  /// Creates a valid result.
  KeyValid(List<AiModelInfo> models) : models = List.unmodifiable(models);

  /// The models the list call returned (may be empty).
  final List<AiModelInfo> models;

  @override
  String toString() => 'KeyValid(${models.length} models)';
}

/// The key test failed with [failure] (`keyInvalid`, `quotaExceeded`, `offline`, …).
final class KeyRejected extends KeyCheck {
  /// Creates a failed result.
  const KeyRejected(this.failure);

  /// Why.
  final AiFailure failure;

  @override
  String toString() => 'KeyRejected($failure)';
}

/// One bring-your-own-key provider (D-48).
abstract interface class LlmProvider {
  /// Which provider.
  AiProviderId get id;

  /// The allow-listed host (D-66).
  String get host;

  /// The shipped curated models (refreshed per release by AIS-40).
  List<AiModelInfo> get curatedModels;

  /// Capabilities of [modelId]: curated, then the last live list, then
  /// [ProviderCapabilities.conservative].
  ProviderCapabilities capabilitiesOf(String modelId);

  /// Builds the exact body for [request] on [modelId]. Pure, no key, no I/O; the disclosure is
  /// built from the result. Throws [ArgumentError] when the model cannot take the request (audio
  /// on a text-only model, a body above `maxRequestBytes`).
  PreparedRequest prepare(String modelId, LlmRequest request);

  /// A content-free list-models call that checks [key] (15 s total).
  Future<KeyCheck> testKey(ApiKey key, ProviderProbeConsent consent);

  /// The models [key] can use, from the provider's list endpoint. Throws [AiFailure].
  Future<List<AiModelInfo>> listModels(ApiKey key, ProviderProbeConsent consent);

  /// Sends [prepared], whose hash [ticket] must carry, and parses the reply. Throws [AiFailure].
  Future<LlmResponse> send(ApiKey key, PreparedRequest prepared, AiSendTicket ticket, {CancelToken? cancel});
}
