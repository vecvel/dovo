// OWNER: AIS-43
//
// How the AI layer gets providers (AI_STUDIO_PLAN §7.1 D-70a; ARCH v1.2 §4.2 rule 16, §7.2 item 1):
// the app root registers one AiProviderBuilder per provider (AIS-37 wires the five adapters), and
// only AiLayer calls them, only while the switch is on, each time over a transport it constructs
// for one job (D-47: one HttpClient per job, closed afterwards). No other package builds a provider
// or a transport (architecture test, rule 16).

import 'package:danaview_ai_providers/danaview_ai_providers.dart';
import 'package:meta/meta.dart';

import 'ai_embeddings.dart';

/// What a builder gets: the job's transport and the last live model list of the provider.
@immutable
final class AiProviderBuildContext {
  /// Creates the context.
  AiProviderBuildContext({required this.provider, required this.transport, required List<AiModelInfo> liveModels})
      : liveModels = List.unmodifiable(liveModels);

  /// The provider to build.
  final AiProviderId provider;

  /// The transport of this job; the adapter sends through it only.
  final HttpTransport transport;

  /// The models the last Load models returned (empty until then), for `capabilitiesOf`.
  final List<AiModelInfo> liveModels;
}

/// One built provider: its contract adapter and, when it has one, its embeddings endpoint.
@immutable
final class AiProviderBinding {
  /// Creates the binding. [embedder] must be for the same provider as [llm].
  AiProviderBinding(this.llm, {this.embedder}) {
    if (embedder != null && embedder!.id != llm.id) throw ArgumentError('The embedder is for another provider.', 'embedder');
  }

  /// The contract adapter.
  final LlmProvider llm;

  /// The embeddings endpoint, if the provider offers one (D-70a).
  final AiEmbedder? embedder;
}

/// Builds a provider over a job's transport. Registered at the app root; called only by AiLayer.
typedef AiProviderBuilder = AiProviderBinding Function(AiProviderBuildContext context);

/// How AiLayer configures each job's transport (D-47, D-66).
@immutable
final class AiTransportConfig {
  /// Creates the config. [allowLoopback] is `!kReleaseMode` from the app; [loopbackOverride] is the
  /// `DANAVIEW_AI_FAKE_HOST` value (AIS-38's loopback fake provider).
  const AiTransportConfig({
    this.allowLoopback = false,
    this.loopbackOverride,
    this.retryPolicy = const RetryPolicy(),
    this.log,
    this.maxConcurrentPerProvider = 2,
    this.requestsPerMinute = 20,
  });

  /// Whether the loopback override may be honoured.
  final bool allowLoopback;

  /// The loopback `host:port`, if any.
  final String? loopbackOverride;

  /// Retries of identical bytes within a job.
  final RetryPolicy retryPolicy;

  /// Receives content-free transport events (rule 15).
  final TransportLogSink? log;

  /// Requests in flight per provider across jobs (§3.8: at most 2).
  final int maxConcurrentPerProvider;

  /// Request starts per minute per provider.
  final int requestsPerMinute;

  /// The allow-list of one job's transport.
  HostAllowList allowList() => HostAllowList(allowLoopback: allowLoopback, loopbackOverride: loopbackOverride);
}
