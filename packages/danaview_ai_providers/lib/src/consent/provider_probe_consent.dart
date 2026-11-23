// OWNER: AIS-08
//
// ProviderProbeDisclosure and ProviderProbeConsent: consent for a content-free key test or model
// list (AI_STUDIO_PLAN D-45, rule 13/17: `ProviderProbeConsent.accepted(` appears only in
// packages/danaview_ai_ui/lib/src/settings/provider_sheet.dart).

import '../contracts/provider_id.dart';

/// What a probe does (D-45: "Test key" and "Load models" send no project content).
enum ProviderProbeKind {
  /// Test key: one list-models call.
  testKey,

  /// Load models: one list-models call.
  listModels,
}

/// The one-line disclosure of a probe: provider, host, and that no content is sent.
final class ProviderProbeDisclosure {
  /// Creates the disclosure.
  ProviderProbeDisclosure({required this.provider, required this.kind}) : host = provider.host;

  /// The provider.
  final AiProviderId provider;

  /// Its host (D-66).
  final String host;

  /// Test key or Load models.
  final ProviderProbeKind kind;

  @override
  String toString() => 'ProviderProbeDisclosure(${provider.name}, ${kind.name})';
}

/// The user's tap on Test key or Load models. Only the provider sheet constructs it (rule 17).
final class ProviderProbeConsent {
  /// The user accepted [disclosure] at [at].
  ProviderProbeConsent.accepted(this.disclosure, DateTime at) : acceptedAt = at;

  /// What the user saw.
  final ProviderProbeDisclosure disclosure;

  /// When.
  final DateTime acceptedAt;

  /// The provider the probe may contact.
  AiProviderId get provider => disclosure.provider;

  @override
  String toString() => 'ProviderProbeConsent(${provider.name}, ${disclosure.kind.name})';
}
