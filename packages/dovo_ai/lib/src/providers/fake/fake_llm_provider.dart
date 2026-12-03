// OWNER: AIS-08
//
// FakeLlmProvider: an in-memory LlmProvider for AI Studio and UI tests (AI_STUDIO_PLAN §3.10). It
// prepares deterministic bodies, enforces the consent ticket exactly like the transport (a body
// whose hash the ticket lacks fails as notConsented), records what it was asked to send, and plays
// scripted replies or failures. It never opens a socket.

import 'dart:async';
import 'dart:convert';

import '../consent/provider_probe_consent.dart';
import '../consent/send_ticket.dart';
import '../contracts/ai_failure.dart';
import '../contracts/api_key.dart';
import '../contracts/capabilities.dart';
import '../contracts/llm_provider.dart';
import '../contracts/llm_request.dart';
import '../contracts/llm_response.dart';
import '../contracts/model_info.dart';
import '../contracts/provider_id.dart';
import '../transport/cancel_token.dart';

/// A scripted outcome of one [FakeLlmProvider.send]: a response, or a failure to throw.
typedef FakeOutcome = ({LlmResponse? response, AiFailure? failure, Duration delay});

/// An in-memory provider.
final class FakeLlmProvider implements LlmProvider {
  /// Creates a fake for [id] with [curatedModels] (one schema+audio model by default).
  FakeLlmProvider({
    this.id = AiProviderId.gemini,
    List<AiModelInfo>? curatedModels,
    this.keyCheck,
    this.onSend,
  }) : curatedModels = List.unmodifiable(curatedModels ??
            const [
              AiModelInfo(
                id: 'fake-model',
                displayName: 'Fake model',
                caps: ProviderCapabilities(audioInput: true, jsonSchema: true, jsonObject: true),
                curated: true,
              ),
            ]);

  @override
  final AiProviderId id;

  @override
  String get host => id.host;

  @override
  final List<AiModelInfo> curatedModels;

  /// What [testKey] returns (default: valid with [curatedModels]).
  KeyCheck? keyCheck;

  /// Answers sends when the script is empty; null answers `{}` with stop.
  FutureOr<LlmResponse> Function(PreparedRequest prepared)? onSend;

  final List<FakeOutcome> _script = [];

  /// Every request prepared, in order.
  final List<PreparedRequest> prepared = [];

  /// Every request sent (after the ticket check), in order.
  final List<PreparedRequest> sent = [];

  /// Probe consents received.
  final List<ProviderProbeConsent> probes = [];

  /// Queues a reply with [json] text.
  void enqueueJson(Object json, {LlmUsage? usage, FinishReason finish = FinishReason.stop, Duration delay = Duration.zero}) =>
      _script.add((response: LlmResponse(json: jsonEncode(json), usage: usage, finish: finish), failure: null, delay: delay));

  /// Queues a raw reply.
  void enqueueResponse(LlmResponse response, {Duration delay = Duration.zero}) =>
      _script.add((response: response, failure: null, delay: delay));

  /// Queues a failure.
  void enqueueFailure(AiFailure failure, {Duration delay = Duration.zero}) =>
      _script.add((response: null, failure: failure, delay: delay));

  @override
  ProviderCapabilities capabilitiesOf(String modelId) {
    for (final m in curatedModels) {
      if (m.id == modelId) return m.caps;
    }
    return ProviderCapabilities.conservative;
  }

  @override
  PreparedRequest prepare(String modelId, LlmRequest request) {
    final caps = capabilitiesOf(modelId);
    if (request.hasAudio && !caps.audioInput) throw ArgumentError('Model `$modelId` cannot take audio.');
    // EXTENDED: AIS-43 (image parts need imageInput, D-70a)
    if (request.hasImages && !caps.imageInput) throw ArgumentError('Model `$modelId` cannot take images.');
    final body = {
      'model': modelId,
      'contract': request.contractId,
      'system': request.system,
      'temperature': request.temperature,
      'maxOutputTokens': request.maxOutputTokens,
      'schema': request.schema.schema,
      'parts': [
        for (final p in request.parts)
          switch (p) {
            LlmTextPart(:final text) => {'text': text},
            LlmWavAudioPart(:final wavBytes, :final label) => {'wav': base64Encode(wavBytes), if (label != null) 'label': label},
            // EXTENDED: AIS-43 (image parts, D-70a)
            LlmImagePart(:final imageBytes, :final mimeType, :final label) => {
                'image': base64Encode(imageBytes),
                'mime': mimeType,
                if (label != null) 'label': label,
              },
          },
      ],
    };
    final p = PreparedRequest.json(provider: id, modelId: modelId, path: '/fake/v1/generate', json: body, contractId: request.contractId);
    if (p.bytes.length > caps.maxRequestBytes) throw ArgumentError('The request is larger than `$modelId` accepts.');
    prepared.add(p);
    return p;
  }

  @override
  Future<KeyCheck> testKey(ApiKey key, ProviderProbeConsent consent) async {
    if (consent.provider != id) return const KeyRejected(AiNotConsented());
    probes.add(consent);
    return keyCheck ?? KeyValid(curatedModels);
  }

  @override
  Future<List<AiModelInfo>> listModels(ApiKey key, ProviderProbeConsent consent) async {
    if (consent.provider != id) throw const AiNotConsented();
    probes.add(consent);
    final check = keyCheck;
    if (check is KeyRejected) throw check.failure;
    return check is KeyValid ? check.models : curatedModels;
  }

  @override
  Future<LlmResponse> send(ApiKey key, PreparedRequest prepared, AiSendTicket ticket, {CancelToken? cancel}) async {
    if (prepared.provider != id || !ticket.covers(id, PreparedRequest.sha256Hex(prepared.bytes))) throw const AiNotConsented();
    if (cancel != null && cancel.isCancelled) throw const AiCancelled();
    sent.add(prepared);
    if (_script.isEmpty) {
      final handler = onSend;
      return handler == null ? const LlmResponse(json: '{}', finish: FinishReason.stop) : await handler(prepared);
    }
    final next = _script.removeAt(0);
    if (next.delay > Duration.zero) {
      final cancelled = Object();
      final winner = await Future.any<Object?>([
        Future<Object?>.delayed(next.delay),
        if (cancel != null) cancel.whenCancelled.then((_) => cancelled),
      ]);
      if (identical(winner, cancelled)) throw const AiCancelled();
    }
    if (next.failure != null) throw next.failure!;
    return next.response!;
  }

  @override
  String toString() => 'FakeLlmProvider(${id.name})';
}
