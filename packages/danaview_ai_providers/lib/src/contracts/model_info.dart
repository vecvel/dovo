// OWNER: AIS-08
//
// AiModelInfo: model id, display name and capabilities, from the curated list or list-models
// (AI_STUDIO_PLAN D-48).

import 'capabilities.dart';

/// One model a provider offers (D-48).
final class AiModelInfo {
  /// Creates a model entry.
  const AiModelInfo({required this.id, required this.displayName, required this.caps, this.curated = false});

  /// The provider's model id, sent in requests.
  final String id;

  /// The name shown in the model picker.
  final String displayName;

  /// What the model can do.
  final ProviderCapabilities caps;

  /// Whether it comes from the shipped curated list rather than a live list (D-48).
  final bool curated;

  @override
  bool operator ==(Object other) =>
      other is AiModelInfo && other.id == id && other.displayName == displayName && other.caps == caps && other.curated == curated;

  @override
  int get hashCode => Object.hash(id, displayName, caps, curated);

  @override
  String toString() => 'AiModelInfo($id, curated: $curated)';
}
