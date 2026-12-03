// OWNER: AIS-09
//
// The Google Gemini adapter (AI_STUDIO_PLAN D-47, D-48, D-50, D-66):
// `https://generativelanguage.googleapis.com/v1beta`, key in `x-goog-api-key` (added by the
// transport; the URL key form is banned, rule 15), `GET /models` (paged, filtered by
// `supportedGenerationMethods`) for the key test and the live list, `POST /models/{m}:generateContent`
// for sends with `systemInstruction`, `contents.parts` (text and `inline_data` audio/wav) and
// `generationConfig` (`responseMimeType` + `responseSchema` in Gemini's OpenAPI subset).
// Endpoint details follow the public references and carry [VERIFY] notes for AIS-40 (V-S1, V-S2, V-S5):
//   https://ai.google.dev/api/models (list, supportedGenerationMethods, pageSize/pageToken)
//   https://ai.google.dev/api/generate-content (request, candidates, finishReason, usageMetadata)
//   https://ai.google.dev/api/caching#Schema (responseSchema subset, enum format, propertyOrdering)
//   https://ai.google.dev/gemini-api/docs/troubleshooting (error codes and statuses)
//   https://ai.google.dev/gemini-api/docs/rate-limits (per-minute and per-day quotas)

import 'dart:convert';

import '../consent/send_ticket.dart';
import '../contracts/ai_failure.dart';
import '../contracts/api_key.dart';
import '../contracts/capabilities.dart';
import '../contracts/llm_request.dart';
import '../contracts/llm_response.dart';
import '../contracts/model_info.dart';
import '../contracts/provider_id.dart';
import '../json/json_schema_lite.dart';
import '../transport/cancel_token.dart';
import '../transport/http_transport.dart';
import 'openai_compatible.dart';

/// Google Gemini over the Generative Language API v1beta.
///
/// A reply cut off by `maxOutputTokens` comes back with [FinishReason.length] and its usage (D-51
/// fails the batch); a blocked prompt (`promptFeedback.blockReason`) or a safety stop is
/// [AiContentBlocked]; `RESOURCE_EXHAUSTED` is quota when a per-day quota is named, rate limited
/// otherwise.
final class GeminiProvider extends RestLlmProvider {
  /// Creates the adapter over a Gemini [transport].
  GeminiProvider({required super.transport, super.liveModels, super.clock});

  /// The API path prefix.
  static const String basePath = '/v1beta';

  /// The Gemini 2.x and later text models: audio and image input, schema mode; 20 MB inline request limit,
  /// kept at 18 MB [VERIFY V-S2, V-S3].
  static const ProviderCapabilities _gemini = ProviderCapabilities(
    audioInput: true,
    jsonSchema: true,
    jsonObject: true,
    imageInput: true,
    maxRequestBytes: 18 * 1024 * 1024,
    contextTokens: 1048576,
    maxOutputTokens: 65536,
  );

  /// The shipped curated models (D-48), refreshed by AIS-40 [VERIFY V-S1].
  static const List<AiModelInfo> curated = [
    AiModelInfo(id: 'gemini-2.5-flash', displayName: 'Gemini 2.5 Flash', caps: _gemini, curated: true),
    AiModelInfo(id: 'gemini-2.5-flash-lite', displayName: 'Gemini 2.5 Flash-Lite', caps: _gemini, curated: true),
    AiModelInfo(id: 'gemini-2.5-pro', displayName: 'Gemini 2.5 Pro', caps: _gemini, curated: true),
  ];

  /// Finish reasons that mean the safety system stopped the reply [VERIFY].
  static const Set<String> blockedFinishReasons = {
    'SAFETY',
    'RECITATION',
    'BLOCKLIST',
    'PROHIBITED_CONTENT',
    'SPII',
    'IMAGE_SAFETY',
  };

  static final RegExp _modelId = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*$');

  @override
  AiProviderId get id => AiProviderId.gemini;

  @override
  List<AiModelInfo> get curatedModels => curated;

  @override
  int get maxModelPages => 5;

  /// [modelId] without a leading `models/`. Throws [ArgumentError] for an id that could change the
  /// request path (a slash, `:`, `?`, `#` or spaces).
  static String bareModelId(String modelId) {
    final bare = modelId.startsWith('models/') ? modelId.substring('models/'.length) : modelId;
    if (!_modelId.hasMatch(bare)) throw ArgumentError.value(modelId, 'modelId', 'is not a Gemini model id');
    return bare;
  }

  @override
  ProviderCapabilities capabilitiesOf(String modelId) =>
      super.capabilitiesOf(modelId.startsWith('models/') ? modelId.substring('models/'.length) : modelId);

  @override
  ({String path, Map<String, String> headers}) modelsRequest(String? pageToken) => (
        path: pageToken == null
            ? '$basePath/models?pageSize=1000'
            : '$basePath/models?pageSize=1000&pageToken=${Uri.encodeQueryComponent(pageToken)}',
        headers: const {},
      );

  @override
  PreparedRequest prepare(String modelId, LlmRequest request) {
    final model = bareModelId(modelId);
    final caps = capabilitiesOf(model);
    checkRequestFitsModel(model, request, caps);
    final mode = structuredOutputModeOf(caps);
    final body = <String, Object?>{
      'systemInstruction': {
        'parts': [
          {'text': mode == StructuredOutputMode.jsonSchema ? request.system : systemWithSchema(request.system, request.schema)},
        ],
      },
      'contents': [
        {'role': 'user', 'parts': userParts(request.parts)},
      ],
      'generationConfig': {
        'temperature': request.temperature,
        'maxOutputTokens': request.maxOutputTokens,
        if (mode != StructuredOutputMode.promptOnly) 'responseMimeType': 'application/json',
        if (mode == StructuredOutputMode.jsonSchema) 'responseSchema': geminiSchemaOf(request.schema),
      },
    };
    final prepared = PreparedRequest.json(
      provider: id,
      modelId: model,
      path: '$basePath/models/$model:generateContent',
      json: body,
      contractId: request.contractId,
    );
    checkRequestSize(prepared, caps);
    return prepared;
  }

  /// The user turn's parts: text as data, each clip as `inline_data` audio/wav, a label text before
  /// each labelled clip (D-50).
  List<Map<String, Object?>> userParts(List<LlmPart> parts) => [
        for (final p in parts)
          ...switch (p) {
            LlmTextPart(:final text) => [
                {'text': text},
              ],
            LlmWavAudioPart(:final wavBytes, :final label) => [
                if (label != null) {'text': audioLabelText(label)},
                {
                  'inline_data': {'mime_type': 'audio/wav', 'data': base64Encode(wavBytes)},
                },
              ],
            // EXTENDED: AIS-43 (image parts as inline_data, D-70a) [VERIFY: AIS-53]
            LlmImagePart(:final imageBytes, :final mimeType, :final label) => [
                if (label != null) {'text': imageLabelText(label)},
                {
                  'inline_data': {'mime_type': mimeType, 'data': base64Encode(imageBytes)},
                },
              ],
          },
      ];

  @override
  Future<LlmResponse> send(ApiKey key, PreparedRequest prepared, AiSendTicket ticket, {CancelToken? cancel}) async {
    final response = await sendChecked(key, prepared, ticket, cancel: cancel);
    return parseGenerateResponse(response);
  }

  /// Parses a 2xx `generateContent` [response]: the first candidate's text parts (thought parts
  /// skipped), `finishReason` and `usageMetadata` (thinking tokens count as output). Throws
  /// [AiContentBlocked] for a blocked prompt or a safety stop, [AiMalformedResponse] when the reply
  /// cannot be read.
  LlmResponse parseGenerateResponse(TransportResponse response) {
    final json = decodeJsonObject(response.body);
    if (json == null) throw const AiMalformedResponse();
    final feedback = json['promptFeedback'];
    final candidates = json['candidates'];
    if (candidates is! List<Object?> || candidates.isEmpty) {
      if (feedback is Map<String, Object?> && feedback['blockReason'] is String) throw const AiContentBlocked();
      throw const AiMalformedResponse();
    }
    final candidate = candidates.first;
    if (candidate is! Map<String, Object?>) throw const AiMalformedResponse();
    final finishRaw = candidate['finishReason'];
    if (finishRaw is String && blockedFinishReasons.contains(finishRaw)) throw const AiContentBlocked();
    final finish = switch (finishRaw) {
      'STOP' => FinishReason.stop,
      'MAX_TOKENS' => FinishReason.length,
      _ => FinishReason.other,
    };
    final content = candidate['content'];
    final parts = content is Map<String, Object?> ? content['parts'] : null;
    final texts = <String>[];
    if (parts is List<Object?>) {
      for (final part in parts) {
        if (part is! Map<String, Object?> || part['thought'] == true) continue;
        final t = part['text'];
        if (t is String) texts.add(t);
      }
    }
    if (texts.isEmpty && finish != FinishReason.length) throw const AiMalformedResponse();
    return LlmResponse(json: texts.join(), usage: parseUsage(json['usageMetadata']), finish: finish, attempts: response.attempts);
  }

  /// `promptTokenCount` in, `candidatesTokenCount` + `thoughtsTokenCount` out.
  static LlmUsage? parseUsage(Object? meta) {
    if (meta is! Map<String, Object?>) return null;
    final input = jsonInt(meta['promptTokenCount']);
    if (input == null || input < 0) return null;
    final candidates = jsonInt(meta['candidatesTokenCount']) ?? 0;
    final thoughts = jsonInt(meta['thoughtsTokenCount']) ?? 0;
    if (candidates < 0 || thoughts < 0) return null;
    return LlmUsage(inputTokens: input, outputTokens: candidates + thoughts);
  }

  /// Gemini errors are `{"error": {"code", "message", "status", "details"}}` [VERIFY V-S5]:
  /// `RESOURCE_EXHAUSTED` is quota when a `QuotaFailure` names a per-day quota (not retried),
  /// otherwise rate limited with the `RetryInfo` delay; an `API_KEY_INVALID` reason (sent as 400)
  /// or `PERMISSION_DENIED` is key invalid; `NOT_FOUND` is model unavailable; an input over the
  /// token limit is too large; `FAILED_PRECONDITION` (region or billing) is a provider error.
  @override
  AiFailure mapError(TransportResponse response) {
    final fallback = response.statusFailure(clock.now());
    final error = decodeJsonObject(response.body)?['error'];
    if (error is! Map<String, Object?>) return fallback;
    final status = error['status'] is String ? error['status']! as String : '';
    final message = error['message'] is String ? (error['message']! as String).toLowerCase() : '';
    final details = error['details'] is List<Object?>
        ? (error['details']! as List<Object?>).whereType<Map<String, Object?>>()
        : const <Map<String, Object?>>[];
    final reasons = {
      for (final d in details)
        if (d['reason'] is String) d['reason']! as String
    };

    if (status == 'RESOURCE_EXHAUSTED' || response.statusCode == 429) {
      final quotaIds = [
        for (final d in details)
          if (d['violations'] is List<Object?>)
            for (final v in (d['violations']! as List<Object?>).whereType<Map<String, Object?>>())
              '${v['quotaId'] ?? ''} ${v['quotaMetric'] ?? ''}'.toLowerCase(),
      ];
      if (quotaIds.any((q) => q.contains('perday'))) return const AiQuotaExceeded();
      Duration? retry = fallback is AiRateLimited ? fallback.retryAfter : null;
      for (final d in details) {
        final delay = d['retryDelay'];
        if (retry == null && delay is String) retry = parseDuration(delay);
      }
      return AiRateLimited(retryAfter: retry);
    }
    if (reasons.contains('API_KEY_INVALID') ||
        reasons.contains('API_KEY_SERVICE_BLOCKED') ||
        status == 'UNAUTHENTICATED' ||
        status == 'PERMISSION_DENIED') {
      return const AiKeyInvalid();
    }
    if (status == 'NOT_FOUND') return const AiModelUnavailable();
    if (status == 'INVALID_ARGUMENT' && message.contains('token') && (message.contains('exceed') || message.contains('too long'))) {
      return const AiRequestTooLarge();
    }
    if (status == 'FAILED_PRECONDITION') return AiProviderError(response.statusCode);
    return fallback;
  }

  /// A protobuf JSON duration (`"43s"`, `"1.5s"`), or null.
  static Duration? parseDuration(String value) {
    final m = RegExp(r'^(\d+(?:\.\d+)?)s$').firstMatch(value.trim());
    if (m == null) return null;
    return Duration(milliseconds: (double.parse(m[1]!) * 1000).round());
  }

  /// One models page: `models[]` entries with `generateContent` in `supportedGenerationMethods`,
  /// and `nextPageToken`.
  @override
  ({List<AiModelInfo> models, String? next}) parseModels(Map<String, Object?> json) {
    final list = json['models'];
    if (list != null && list is! List<Object?>) throw const AiMalformedResponse();
    final models = <AiModelInfo>[];
    for (final entry in (list as List<Object?>?) ?? const []) {
      if (entry is! Map<String, Object?>) continue;
      final name = entry['name'];
      final methods = entry['supportedGenerationMethods'];
      if (name is! String || methods is! List<Object?> || !methods.contains('generateContent')) continue;
      final id = name.startsWith('models/') ? name.substring('models/'.length) : name;
      if (!_modelId.hasMatch(id)) continue;
      final curatedEntry = curatedModel(id);
      final display = entry['displayName'];
      final caps = curatedEntry?.caps ?? liveCapabilities(id, entry);
      if (caps == null) continue;
      models.add(AiModelInfo(
        id: id,
        displayName: curatedEntry?.displayName ?? (display is String && display.isNotEmpty ? display : id),
        caps: caps,
      ));
    }
    final next = json['nextPageToken'];
    return (models: models, next: next is String && next.isNotEmpty ? next : null);
  }

  /// Capabilities of a listed model that is not curated: `gemini-` text models take audio and
  /// schema mode (with the listed token limits); image, speech, embedding and live models are
  /// skipped; anything else (e.g. Gemma) is conservative with its listed limits.
  ProviderCapabilities? liveCapabilities(String id, Map<String, Object?> entry) {
    final m = id.toLowerCase();
    const excluded = ['embedding', 'imagen', 'image', 'tts', 'live', 'veo', 'aqa'];
    if (excluded.any(m.contains)) return null;
    final input = jsonInt(entry['inputTokenLimit']);
    final output = jsonInt(entry['outputTokenLimit']);
    final base = m.startsWith('gemini-') ? _gemini : ProviderCapabilities.conservative;
    return base.copyWith(
      contextTokens: input != null && input > 0 ? input : null,
      maxOutputTokens: output != null && output > 0 ? output : null,
    );
  }
}

/// [spec] converted to Gemini's `responseSchema` subset (OpenAPI 3.0 Schema) [VERIFY V-S1]:
/// upper-case `type`; `["t", "null"]` becomes `t` with `nullable: true` (several non-null types
/// become `anyOf`); `additionalProperties` is dropped (our validator enforces it); a string `enum`
/// gets `format: "enum"` and a non-string `enum` is dropped; `propertyOrdering` keeps the schema's
/// property order; `required`, `items`, `minItems`/`maxItems`, `minLength`/`maxLength`,
/// `minimum`/`maximum` and `description` pass through.
Map<String, Object?> geminiSchemaOf(JsonSchemaSpec spec) => _geminiSchema(spec.schema);

Map<String, Object?> _geminiSchema(Map<String, Object?> s) {
  final out = <String, Object?>{};
  final type = s['type'];
  final types = switch (type) {
    String() => [type],
    List<Object?>() => type.whereType<String>().toList(),
    _ => const <String>[],
  };
  final nonNull = types.where((t) => t != 'null').toList();
  final nullable = types.contains('null');
  if (nonNull.length > 1) {
    return {
      'anyOf': [
        for (final t in nonNull) _geminiSchema({...s, 'type': t}),
      ],
      if (nullable) 'nullable': true,
    };
  }
  if (nonNull.length == 1) out['type'] = nonNull.single.toUpperCase();
  if (nullable) out['nullable'] = true;
  final description = s['description'];
  if (description is String) out['description'] = description;
  final en = s['enum'];
  if (en is List<Object?> && en.every((e) => e is String) && (nonNull.isEmpty || nonNull.single == 'string')) {
    out['type'] = 'STRING';
    out['format'] = 'enum';
    out['enum'] = List<Object?>.of(en);
  }
  final props = s['properties'];
  if (props is Map<String, Object?>) {
    out['properties'] = {
      for (final e in props.entries)
        if (e.value is Map<String, Object?>) e.key: _geminiSchema(e.value! as Map<String, Object?>),
    };
    out['propertyOrdering'] = props.keys.toList();
  }
  final required = s['required'];
  if (required is List<Object?>) out['required'] = List<Object?>.of(required);
  final items = s['items'];
  if (items is Map<String, Object?>) out['items'] = _geminiSchema(items);
  for (final k in const ['minItems', 'maxItems', 'minLength', 'maxLength', 'minimum', 'maximum']) {
    if (s[k] != null) out[k] = s[k];
  }
  return out;
}
