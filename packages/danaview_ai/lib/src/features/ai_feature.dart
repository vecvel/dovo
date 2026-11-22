// OWNER: AIS-43
//
// The AiFeature registry (AI_STUDIO_PLAN §7.1 D-70a; ARCH v1.2 §7.1, §7.3): every feature that may
// send declares the contracts it may send and the capabilities it needs. A request outside its
// feature's declaration is refused while planning, before any body is built.

import 'package:danaview_ai_providers/danaview_ai_providers.dart';
import 'package:meta/meta.dart';

import '../client/ai_embeddings.dart';

/// What a request needs from a model (D-70a).
enum AiCapability {
  /// Text in and out (every request).
  text,

  /// Inline WAV clips (D-50; `ProviderCapabilities.audioInput`).
  audio,

  /// Inline images (`ProviderCapabilities.imageInput`).
  image,

  /// An embeddings endpoint (`ProviderCapabilities.embeddings`).
  embeddings;

  /// Whether a model with [caps] offers this capability.
  bool offeredBy(ProviderCapabilities caps) => switch (this) {
        AiCapability.text => caps.text,
        AiCapability.audio => caps.audioInput,
        AiCapability.image => caps.imageInput,
        AiCapability.embeddings => caps.embeddings,
      };
}

/// The features that may send through the AI layer (D-70a). Camera and documents are reserved for
/// 1.3.0 and may send nothing yet.
enum AiFeature {
  /// The video editor's AI Studio (danaview_ai_studio).
  editor,

  /// AI search over the Files & Media Home (danaview_search, D-70h, D-70i).
  search,

  /// The native camera (1.3.0).
  camera,

  /// Documents (1.3.0).
  documents,
}

/// What one feature may send (D-70a).
@immutable
final class AiFeatureSpec {
  /// Creates a spec.
  AiFeatureSpec({
    required this.feature,
    required Set<String> contracts,
    required Set<AiCapability> capabilities,
    this.shipped = true,
  })  : contracts = Set.unmodifiable(contracts),
        capabilities = Set.unmodifiable(capabilities);

  /// The feature.
  final AiFeature feature;

  /// The versioned contract ids it may send (ARCH v1.2 §7.3).
  final Set<String> contracts;

  /// The capabilities its requests may need.
  final Set<AiCapability> capabilities;

  /// False for a reserved feature, which may send nothing.
  final bool shipped;

  @override
  String toString() => 'AiFeatureSpec(${feature.name}, ${contracts.length} contracts)';
}

/// Why the registry refused a request.
enum AiFeatureRefusal {
  /// The feature is reserved (camera, documents) and may send nothing yet.
  featureNotShipped,

  /// The request carries a contract the feature does not declare.
  contractNotDeclared,

  /// The request needs a capability the feature does not declare (e.g. audio from search).
  capabilityNotDeclared,

  /// The chosen model lacks a capability the request needs.
  modelLacksCapability,
}

/// A request refused by the [AiFeatureRegistry] while planning. Carries no content.
final class AiFeatureRefused implements Exception {
  /// Creates the refusal.
  const AiFeatureRefused(this.feature, this.reason, {this.capability});

  /// The feature that asked.
  final AiFeature feature;

  /// Why.
  final AiFeatureRefusal reason;

  /// The capability concerned, for the capability refusals.
  final AiCapability? capability;

  @override
  String toString() => 'AiFeatureRefused(${feature.name}, ${reason.name}${capability == null ? '' : ', ${capability!.name}'})';
}

/// The registry of [AiFeatureSpec]s (D-70a).
final class AiFeatureRegistry {
  /// A registry over [specs]; a feature without a spec may send nothing.
  AiFeatureRegistry(Iterable<AiFeatureSpec> specs) : _specs = {for (final s in specs) s.feature: s};

  /// The 1.2.0 registry (ARCH v1.2 §7.3).
  static final AiFeatureRegistry standard = AiFeatureRegistry([
    AiFeatureSpec(
      feature: AiFeature.editor,
      contracts: editorContracts,
      capabilities: const {AiCapability.text, AiCapability.audio},
    ),
    AiFeatureSpec(
      feature: AiFeature.search,
      contracts: searchContracts,
      capabilities: const {AiCapability.text, AiCapability.image, AiCapability.embeddings},
    ),
    AiFeatureSpec(feature: AiFeature.camera, contracts: const {}, capabilities: const {}, shipped: false),
    AiFeatureSpec(feature: AiFeature.documents, contracts: const {}, capabilities: const {}, shipped: false),
  ]);

  /// The editor's contracts (AIS-29, AIS-30, AIS-49).
  static const Set<String> editorContracts = {
    'dv.cleanup.v1',
    'dv.emotion.v1',
    'dv.emoji.v1',
    'dv.speakers.v1',
    'dv.ask.v1',
    'dv.translate.v1',
    'dv.diarize.v1',
  };

  /// Search's contracts: query to filters (AIS-52) and the deep-index description (AIS-53, which
  /// may rename `dv.search.describe.v1` here when it defines the contract).
  static const Set<String> searchContracts = {'dv.search.filters.v1', 'dv.search.describe.v1'};

  final Map<AiFeature, AiFeatureSpec> _specs;

  /// The spec of [feature], or null when it may send nothing.
  AiFeatureSpec? specOf(AiFeature feature) => _specs[feature];

  /// The capabilities [request] needs.
  static Set<AiCapability> needsOf(LlmRequest request) => {
        AiCapability.text,
        if (request.hasAudio) AiCapability.audio,
        if (request.hasImages) AiCapability.image,
      };

  /// The capabilities [request] needs.
  static Set<AiCapability> needsOfEmbed(AiEmbedRequest request) => {
        AiCapability.embeddings,
        if (request.hasImages) AiCapability.image,
      };

  /// Throws [AiFeatureRefused] unless [feature] may send [request] to a model with [caps].
  void checkRequest(AiFeature feature, LlmRequest request, ProviderCapabilities caps) {
    final spec = _shippedSpec(feature);
    if (!spec.contracts.contains(request.contractId)) throw AiFeatureRefused(feature, AiFeatureRefusal.contractNotDeclared);
    _checkCapabilities(spec, needsOf(request), caps);
  }

  /// Throws [AiFeatureRefused] unless [feature] may send [request] to a model with [caps].
  void checkEmbed(AiFeature feature, AiEmbedRequest request, ProviderCapabilities caps) =>
      _checkCapabilities(_shippedSpec(feature), needsOfEmbed(request), caps);

  AiFeatureSpec _shippedSpec(AiFeature feature) {
    final spec = _specs[feature];
    if (spec == null || !spec.shipped) throw AiFeatureRefused(feature, AiFeatureRefusal.featureNotShipped);
    return spec;
  }

  void _checkCapabilities(AiFeatureSpec spec, Set<AiCapability> needs, ProviderCapabilities caps) {
    for (final need in needs) {
      if (need != AiCapability.text && !spec.capabilities.contains(need)) {
        throw AiFeatureRefused(spec.feature, AiFeatureRefusal.capabilityNotDeclared, capability: need);
      }
    }
    for (final need in needs) {
      if (!need.offeredBy(caps)) throw AiFeatureRefused(spec.feature, AiFeatureRefusal.modelLacksCapability, capability: need);
    }
  }
}
