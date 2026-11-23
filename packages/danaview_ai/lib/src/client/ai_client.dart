// OWNER: AIS-43
//
// AiClient: plan -> disclose -> send, embed, key probes (AI_STUDIO_PLAN §7.1 D-70a, D-45; ARCH v1.2
// §7.2). Two implementations: AiOff (the switch is off: every call throws AiStudioOffError and no
// provider or transport is built) and AiOn (ai_layer.dart). Features hold an AiClient from
// AiLayer.client (or `aiClientProvider` in danaview_ai_ui) and never build providers themselves.

import 'package:danaview_ai_providers/danaview_ai_providers.dart';
import 'package:meta/meta.dart';

import '../features/ai_feature.dart';
import 'ai_embeddings.dart';
import 'ai_plan.dart';

/// Thrown by every AiClient call while AI Studio is off (D-45: "off means off").
final class AiStudioOffError implements Exception {
  /// Creates the error.
  const AiStudioOffError();

  @override
  String toString() => 'AiStudioOffError: AI Studio is off';
}

/// A batch outcome of a contract send.
typedef AiSendOutcome = AiBatchOutcome<LlmResponse>;

/// A batch outcome of an embeddings send.
typedef AiEmbedOutcome = AiBatchOutcome<AiEmbedResult>;

/// The shared AI client of every feature (D-70a).
abstract interface class AiClient {
  /// Whether AI Studio is on. False for [AiOff].
  bool get isOn;

  /// The providers the app registered, in [AiProviderId] order.
  List<AiProviderId> get providers;

  /// The curated models of [provider] (refreshed per release, AIS-40).
  List<AiModelInfo> curatedModels(AiProviderId provider);

  /// The capabilities of [model] on [provider]: curated, then the last live list, then conservative.
  ProviderCapabilities capabilitiesOf(AiProviderId provider, String model);

  /// Test key (§3.7 d): one content-free list-models call with [key]. Updates the live model list
  /// on success. [consent] must be for [provider].
  Future<KeyCheck> testKey(AiProviderId provider, ApiKey key, ProviderProbeConsent consent);

  /// Load models with the saved key of [provider]; updates the live model list. Throws
  /// [AiKeyMissing] without a saved key, and other [AiFailure]s.
  Future<List<AiModelInfo>> listModels(AiProviderId provider, ProviderProbeConsent consent);

  /// Plans [requests] of [feature] for [model] on [provider], locally: checks the feature registry
  /// and the model's capabilities, prepares every body and builds the disclosure from those bytes.
  /// [items] and [characters] are what the disclosure counts ("120 caption lines, 4,300
  /// characters"). Throws [AiFeatureRefused], or [ArgumentError] when the model cannot take a body
  /// or the provider is not registered.
  AiPlan plan({
    required AiFeature feature,
    required AiProviderId provider,
    required String model,
    required String actionLabel,
    required List<LlmRequest> requests,
    required int items,
    required int characters,
  });

  /// Sends the batches of [plan] (all, or the indices in [only], e.g. failed batches again with
  /// identical bytes) under [consent], which must cover every body of the plan; otherwise throws
  /// [AiNotConsented] before any I/O. Reads the key right before sending and throws [AiKeyMissing]
  /// without one. Batches go in order; a failure that would repeat (key, quota, offline, rate,
  /// cancel, switch off) skips the rest. Records usage of every reply in the ledger.
  Future<List<AiSendOutcome>> send(
    AiPlan plan,
    AiSendConsent consent, {
    Iterable<int>? only,
    CancelToken? cancel,
    void Function(AiSendOutcome outcome)? onBatch,
  });

  /// Plans embeddings of [requests] (one batch each) for [feature], like [plan].
  AiEmbedPlan planEmbed({
    required AiFeature feature,
    required AiProviderId provider,
    required String model,
    required String actionLabel,
    required List<AiEmbedRequest> requests,
  });

  /// Sends the batches of [plan] under [consent], like [send].
  Future<List<AiEmbedOutcome>> embed(
    AiEmbedPlan plan,
    AiSendConsent consent, {
    Iterable<int>? only,
    CancelToken? cancel,
    void Function(AiEmbedOutcome outcome)? onBatch,
  });
}

/// The client while AI Studio is off (D-45, ARCH v1.2 §7.2 item 1): builds nothing, sends nothing.
@immutable
final class AiOff implements AiClient {
  /// Creates the off client.
  const AiOff();

  @override
  bool get isOn => false;

  @override
  List<AiProviderId> get providers => const [];

  @override
  List<AiModelInfo> curatedModels(AiProviderId provider) => throw const AiStudioOffError();

  @override
  ProviderCapabilities capabilitiesOf(AiProviderId provider, String model) => throw const AiStudioOffError();

  @override
  Future<KeyCheck> testKey(AiProviderId provider, ApiKey key, ProviderProbeConsent consent) =>
      Future.error(const AiStudioOffError());

  @override
  Future<List<AiModelInfo>> listModels(AiProviderId provider, ProviderProbeConsent consent) =>
      Future.error(const AiStudioOffError());

  @override
  AiPlan plan({
    required AiFeature feature,
    required AiProviderId provider,
    required String model,
    required String actionLabel,
    required List<LlmRequest> requests,
    required int items,
    required int characters,
  }) =>
      throw const AiStudioOffError();

  @override
  Future<List<AiSendOutcome>> send(
    AiPlan plan,
    AiSendConsent consent, {
    Iterable<int>? only,
    CancelToken? cancel,
    void Function(AiSendOutcome outcome)? onBatch,
  }) =>
      Future.error(const AiStudioOffError());

  @override
  AiEmbedPlan planEmbed({
    required AiFeature feature,
    required AiProviderId provider,
    required String model,
    required String actionLabel,
    required List<AiEmbedRequest> requests,
  }) =>
      throw const AiStudioOffError();

  @override
  Future<List<AiEmbedOutcome>> embed(
    AiEmbedPlan plan,
    AiSendConsent consent, {
    Iterable<int>? only,
    CancelToken? cancel,
    void Function(AiEmbedOutcome outcome)? onBatch,
  }) =>
      Future.error(const AiStudioOffError());

  @override
  bool operator ==(Object other) => other is AiOff;

  @override
  int get hashCode => (AiOff).hashCode;

  @override
  String toString() => 'AiOff()';
}
