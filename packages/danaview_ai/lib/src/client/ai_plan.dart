// OWNER: AIS-43
//
// AiPlan and AiEmbedPlan: the immutable result of planning (AI_STUDIO_PLAN §3.6, D-45; ARCH v1.2 §7.2
// item 3). A plan holds the prepared bodies and the disclosure built from exactly those bytes; the
// send view shows `disclosure` and only its Send creates the consent that `AiClient.send` needs.
// Batch outcomes report per-body results, so partial results are always kept (§3.9).

import 'package:danaview_ai_providers/danaview_ai_providers.dart';

import '../features/ai_feature.dart';
import 'ai_embeddings.dart';

/// A planned set of contract calls of one feature to one provider and model.
final class AiPlan {
  /// Creates a plan. Only AiClient plans; the lists must be the same length.
  AiPlan({
    required this.feature,
    required this.provider,
    required this.model,
    required List<LlmRequest> requests,
    required List<PreparedRequest> prepared,
    required this.disclosure,
  })  : requests = List.unmodifiable(requests),
        prepared = List.unmodifiable(prepared) {
    if (requests.length != prepared.length || requests.isEmpty) throw ArgumentError('One prepared body per request.', 'prepared');
  }

  /// The feature that planned.
  final AiFeature feature;

  /// The provider.
  final AiProviderId provider;

  /// The model id.
  final String model;

  /// The provider-neutral requests, one per batch.
  final List<LlmRequest> requests;

  /// The exact bodies, one per batch, in order.
  final List<PreparedRequest> prepared;

  /// "What will be sent", built from [prepared].
  final AiSendDisclosure disclosure;

  /// Number of batches.
  int get batches => prepared.length;

  @override
  String toString() => 'AiPlan(${feature.name}, ${provider.name}, $batches batches)';
}

/// A planned set of embeddings calls of one feature to one provider and model.
final class AiEmbedPlan {
  /// Creates a plan. Only AiClient plans; the lists must be the same length.
  AiEmbedPlan({
    required this.feature,
    required this.provider,
    required this.model,
    required List<AiEmbedRequest> requests,
    required List<PreparedRequest> prepared,
    required this.disclosure,
  })  : requests = List.unmodifiable(requests),
        prepared = List.unmodifiable(prepared) {
    if (requests.length != prepared.length || requests.isEmpty) throw ArgumentError('One prepared body per request.', 'prepared');
  }

  /// The feature that planned.
  final AiFeature feature;

  /// The provider.
  final AiProviderId provider;

  /// The embeddings model id.
  final String model;

  /// The embeddings requests, one per batch.
  final List<AiEmbedRequest> requests;

  /// The exact bodies, one per batch, in order.
  final List<PreparedRequest> prepared;

  /// "What will be sent", built from [prepared].
  final AiSendDisclosure disclosure;

  /// Number of batches.
  int get batches => prepared.length;

  @override
  String toString() => 'AiEmbedPlan(${feature.name}, ${provider.name}, $batches batches)';
}

/// The outcome of one batch of a send: a reply, a failure, or skipped after an earlier failure that
/// would repeat for every batch (key, quota, offline, cancel, switch turned off).
final class AiBatchOutcome<T> {
  /// A batch that got [result].
  const AiBatchOutcome.done(this.index, T this.result)
      : failure = null,
        attempted = true;

  /// A batch that was sent and failed with [failure].
  const AiBatchOutcome.failed(this.index, AiFailure this.failure)
      : result = null,
        attempted = true;

  /// A batch that was not sent because an earlier batch failed with [failure].
  const AiBatchOutcome.skipped(this.index, AiFailure this.failure)
      : result = null,
        attempted = false;

  /// The batch index in the plan.
  final int index;

  /// The reply, when it succeeded.
  final T? result;

  /// Why it failed or was skipped.
  final AiFailure? failure;

  /// Whether its body was handed to the provider.
  final bool attempted;

  /// Whether it succeeded.
  bool get ok => failure == null;

  @override
  String toString() => ok
      ? 'AiBatchOutcome($index, done)'
      : 'AiBatchOutcome($index, ${attempted ? 'failed' : 'skipped'}: ${failure!.kind.name})';
}
