// OWNER: AIS-09
//
// The shared adapter base and the OpenAI-compatible chat-completions base (AI_STUDIO_PLAN D-47,
// D-48, D-50, D-51, §3.5). `RestLlmProvider` holds what every HTTP adapter shares: the job's
// transport, the live model cache behind `capabilitiesOf`, key tests through the list endpoint,
// the audio and size checks of `prepare`, and the quota-aware retry stop. `OpenAiCompatibleProvider`
// builds and parses `/chat/completions` (OpenAI here; OpenRouter and xAI in AIS-10).
//
// Endpoint details follow the providers' public API references and carry [VERIFY] notes that the
// live check (AIS-40, V-S1, V-S5, V-S6) confirms:
//   https://platform.openai.com/docs/api-reference/chat/create
//   https://platform.openai.com/docs/api-reference/models/list
//   https://platform.openai.com/docs/guides/structured-outputs
//   https://platform.openai.com/docs/guides/audio (input_audio parts)
//   https://platform.openai.com/docs/guides/error-codes
//
// Nothing here logs; failures carry fixed text only and never a body, key or caption (rule 30).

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
import '../json/json_schema_lite.dart';
import '../transport/cancel_token.dart';
import '../transport/http_transport.dart';
import '../transport/transport_clock.dart';

/// How an adapter asks for the reply format of one request (D-48).
enum StructuredOutputMode {
  /// Native structured output with the contract's schema.
  jsonSchema,

  /// JSON mode without a schema; the schema goes into the system prompt.
  jsonObject,

  /// No JSON mode; the schema goes into the system prompt. Our validator always runs (D-51).
  promptOnly,
}

/// The mode for a model with [caps]: schema, then JSON mode, then the prompt alone.
StructuredOutputMode structuredOutputModeOf(ProviderCapabilities caps) => caps.jsonSchema
    ? StructuredOutputMode.jsonSchema
    : caps.jsonObject
        ? StructuredOutputMode.jsonObject
        : StructuredOutputMode.promptOnly;

/// The system prompt sent when the schema cannot travel as a parameter ([StructuredOutputMode]
/// `jsonObject` and `promptOnly`): the contract's prompt plus the schema. It contains the word
/// "JSON", which OpenAI's JSON mode requires in the messages [VERIFY].
String systemWithSchema(String system, JsonSchemaSpec schema) =>
    '$system\n\nReply with only one JSON object that matches this JSON Schema:\n${jsonEncode(schema.schema)}';

/// The text part sent just before a labelled image (D-70a).
String imageLabelText(String label) => 'Image $label:';

/// The text part sent just before a labelled audio clip, so the model can tie the clip to an item
/// of the text input (D-50). Contract prompts refer to clips by this form.
String audioLabelText(String label) => 'Audio clip $label:';

/// Throws [ArgumentError] when [request] cannot go to a model with [caps] (D-48): audio on a model
/// without `audioInput`, images on a model without `imageInput` (D-70a).
void checkRequestFitsModel(String modelId, LlmRequest request, ProviderCapabilities caps) {
  if (modelId.isEmpty) throw ArgumentError.value(modelId, 'modelId', 'must not be empty');
  if (request.hasAudio && !caps.audioInput) {
    throw ArgumentError('This model cannot take audio; choose an audio model.', 'request');
  }
  // EXTENDED: AIS-43 (image parts need imageInput, D-70a)
  if (request.hasImages && !caps.imageInput) {
    throw ArgumentError('This model cannot take images; choose an image model.', 'request');
  }
}

/// Throws [ArgumentError] when [prepared] is larger than [caps] allows (D-50 caps).
void checkRequestSize(PreparedRequest prepared, ProviderCapabilities caps) {
  if (prepared.bytes.length > caps.maxRequestBytes) {
    throw ArgumentError('The request is ${prepared.bytes.length} bytes; this model takes at most ${caps.maxRequestBytes}.', 'request');
  }
}

/// The JSON object of a response body, or null when it is not one.
Map<String, Object?>? decodeJsonObject(List<int> body) {
  try {
    final v = jsonDecode(utf8.decode(body));
    return v is Map<String, Object?> ? v : null;
  } on FormatException {
    return null;
  }
}

/// [v] as an int when it is a whole number, else null.
int? jsonInt(Object? v) => switch (v) {
      int() => v,
      double() when v.isFinite && v == v.truncateToDouble() => v.toInt(),
      _ => null,
    };

/// What every HTTP adapter shares (D-48): the job's [transport], the curated and live model lists,
/// key tests through the list endpoint and the quota-aware retry stop.
///
/// One adapter instance serves one job (D-47: one client per job); the caller closes [transport].
/// The live list of an earlier job can be handed over in `liveModels`.
abstract base class RestLlmProvider implements LlmProvider {
  /// Creates an adapter over [transport], which must be [id]'s.
  RestLlmProvider({required this.transport, Iterable<AiModelInfo> liveModels = const [], TransportClock? clock})
      : clock = clock ?? const SystemTransportClock() {
    if (transport.provider != id) throw ArgumentError('The transport is for ${transport.provider.name}, not ${id.name}.', 'transport');
    for (final m in liveModels) {
      _live[m.id] = m;
    }
  }

  /// The job's transport; the only way this adapter reaches the network.
  final HttpTransport transport;

  /// The clock for `Retry-After` dates.
  final TransportClock clock;

  final Map<String, AiModelInfo> _live = {};

  @override
  String get host => id.host;

  /// The models of the last successful list call (or those handed in), by id order.
  List<AiModelInfo> get liveModels => List.unmodifiable(_live.values);

  @override
  ProviderCapabilities capabilitiesOf(String modelId) {
    for (final m in curatedModels) {
      if (m.id == modelId) return m.caps;
    }
    return _live[modelId]?.caps ?? ProviderCapabilities.conservative;
  }

  /// The curated entry of [modelId], or null.
  AiModelInfo? curatedModel(String modelId) {
    for (final m in curatedModels) {
      if (m.id == modelId) return m;
    }
    return null;
  }

  /// Maps a non-2xx [response] to its typed failure. Adapters read their error body; the default
  /// is the status-only mapping.
  AiFailure mapError(TransportResponse response) => response.statusFailure(clock.now());

  /// Whether a retryable [response] means "do not retry": a 429 that maps to quota used up.
  bool isTerminal(TransportResponse response) => response.statusCode == 429 && mapError(response) is AiQuotaExceeded;

  /// The list path and headers of one models page; [pageToken] continues a paged list.
  ({String path, Map<String, String> headers}) modelsRequest(String? pageToken);

  /// Parses one page of the list endpoint: the models and the next page token, if any. Throws
  /// [AiMalformedResponse] when the page cannot be read.
  ({List<AiModelInfo> models, String? next}) parseModels(Map<String, Object?> json);

  /// The most pages one list call follows.
  int get maxModelPages => 1;

  /// Sends [prepared] and returns the 2xx response; any other status becomes its [AiFailure].
  Future<TransportResponse> sendChecked(ApiKey key, PreparedRequest prepared, AiSendTicket ticket, {CancelToken? cancel}) async {
    final response = await transport.send(prepared, key, ticket, cancel: cancel, isTerminal: isTerminal);
    if (!response.isSuccess) throw mapError(response);
    return response;
  }

  @override
  Future<List<AiModelInfo>> listModels(ApiKey key, ProviderProbeConsent consent) async {
    if (consent.provider != id) throw const AiNotConsented();
    final out = <AiModelInfo>[];
    String? token;
    for (var page = 0; page < maxModelPages; page++) {
      final req = modelsRequest(token);
      final response = await transport.probe(req.path, key, consent, headers: req.headers);
      if (!response.isSuccess) throw mapError(response);
      final json = decodeJsonObject(response.body);
      if (json == null) throw const AiMalformedResponse();
      final parsed = parseModels(json);
      out.addAll(parsed.models);
      token = parsed.next;
      if (token == null || token.isEmpty) break;
    }
    final seen = <String>{};
    final models = [
      for (final m in out)
        if (seen.add(m.id)) m,
    ]..sort((a, b) => a.id.compareTo(b.id));
    _live
      ..clear()
      ..addEntries(models.map((m) => MapEntry(m.id, m)));
    return List.unmodifiable(models);
  }

  @override
  Future<KeyCheck> testKey(ApiKey key, ProviderProbeConsent consent) async {
    try {
      return KeyValid(await listModels(key, consent));
    } on AiFailure catch (f) {
      return KeyRejected(f);
    }
  }

  @override
  String toString() => '$runtimeType(${id.name})';
}

/// The OpenAI-compatible `/chat/completions` base (D-48): OpenAI here, OpenRouter and xAI in AIS-10.
///
/// The body is `model`, a `system` and a `user` message (text parts as data, audio as
/// `input_audio` WAV parts, each labelled clip preceded by [audioLabelText]), `response_format`
/// per [structuredOutputModeOf], `temperature` where the model takes it, the output cap in
/// [maxTokensField], and `store: false` where supported. A reply cut off by the cap comes back
/// with [FinishReason.length] and its usage (D-51 fails the batch); a refusal or content filter is
/// [AiContentBlocked].
abstract base class OpenAiCompatibleProvider extends RestLlmProvider {
  /// Creates the adapter over [transport].
  OpenAiCompatibleProvider({required super.transport, super.liveModels, super.clock});

  /// The API path prefix, e.g. `/v1` (OpenAI, xAI) or `/api/v1` (OpenRouter).
  String get basePath;

  /// The name of the output cap field: `max_tokens` (the compatible default) or OpenAI's
  /// `max_completion_tokens` [VERIFY V-S6].
  String get maxTokensField => 'max_tokens';

  /// Whether the body carries `store: false` [VERIFY V-S6].
  bool get sendsStoreFalse => false;

  /// Whether [modelId] accepts `temperature` (OpenAI's reasoning models take only the default).
  bool takesTemperature(String modelId) => true;

  /// Extra provider headers of every request (never a key, cookie or attribution header, D-47).
  Map<String, String> get extraHeaders => const {};

  /// The reply-format mode for [modelId] with [caps].
  StructuredOutputMode outputModeFor(String modelId, ProviderCapabilities caps) => structuredOutputModeOf(caps);

  /// Whether `json_schema` mode sends `strict: true`: only when [schema] already meets strict mode's
  /// rules (every object closed with all properties required), so the model never answers `null`
  /// for a property our validator expects (D-51).
  bool strictSchemaOf(JsonSchemaSpec schema) => isStrictCompatible(schema.schema);

  /// The schema as sent in `json_schema` mode. With [strict], keywords strict mode rejects are
  /// dropped (our validator still enforces them) [VERIFY V-S1].
  Map<String, Object?> wireSchemaOf(JsonSchemaSpec schema, {required bool strict}) =>
      strict ? stripKeywords(schema.schema, strictUnsupportedKeywords) : schema.schema;

  /// The keywords dropped from a strict schema [VERIFY: string length limits are not listed as
  /// supported in the structured-outputs guide].
  Set<String> get strictUnsupportedKeywords => const {'minLength', 'maxLength'};

  @override
  ({String path, Map<String, String> headers}) modelsRequest(String? pageToken) => (path: '$basePath/models', headers: extraHeaders);

  @override
  PreparedRequest prepare(String modelId, LlmRequest request) {
    final caps = capabilitiesOf(modelId);
    checkRequestFitsModel(modelId, request, caps);
    final mode = outputModeFor(modelId, caps);
    final strict = mode == StructuredOutputMode.jsonSchema && strictSchemaOf(request.schema);
    final body = <String, Object?>{
      'model': modelId,
      'messages': [
        {
          'role': 'system',
          'content': mode == StructuredOutputMode.jsonSchema ? request.system : systemWithSchema(request.system, request.schema),
        },
        {'role': 'user', 'content': userContent(request.parts)},
      ],
      if (mode == StructuredOutputMode.jsonSchema)
        'response_format': {
          'type': 'json_schema',
          'json_schema': {
            'name': request.schema.name,
            'strict': strict,
            'schema': wireSchemaOf(request.schema, strict: strict),
          },
        },
      if (mode == StructuredOutputMode.jsonObject) 'response_format': {'type': 'json_object'},
      if (takesTemperature(modelId)) 'temperature': request.temperature,
      maxTokensField: request.maxOutputTokens,
      if (sendsStoreFalse) 'store': false,
    };
    final prepared = PreparedRequest.json(
      provider: id,
      modelId: modelId,
      path: '$basePath/chat/completions',
      json: body,
      headers: extraHeaders,
      contractId: request.contractId,
    );
    checkRequestSize(prepared, caps);
    return prepared;
  }

  /// The user message content: one part per [parts] entry, a label text before each labelled clip.
  List<Map<String, Object?>> userContent(List<LlmPart> parts) => [
        for (final p in parts)
          ...switch (p) {
            LlmTextPart(:final text) => [
                {'type': 'text', 'text': text},
              ],
            LlmWavAudioPart(:final wavBytes, :final label) => [
                if (label != null) {'type': 'text', 'text': audioLabelText(label)},
                {
                  'type': 'input_audio',
                  'input_audio': {'data': base64Encode(wavBytes), 'format': 'wav'},
                },
              ],
            // EXTENDED: AIS-43 (image parts as a data URL, D-70a) [VERIFY: AIS-53]
            LlmImagePart(:final imageBytes, :final mimeType, :final label) => [
                if (label != null) {'type': 'text', 'text': imageLabelText(label)},
                {
                  'type': 'image_url',
                  'image_url': {'url': 'data:$mimeType;base64,${base64Encode(imageBytes)}'},
                },
              ],
          },
      ];

  @override
  Future<LlmResponse> send(ApiKey key, PreparedRequest prepared, AiSendTicket ticket, {CancelToken? cancel}) async {
    final response = await sendChecked(key, prepared, ticket, cancel: cancel);
    return parseChatResponse(response);
  }

  /// Parses a 2xx chat-completions [response]: `choices[0].message.content`, `finish_reason`,
  /// `usage`. Throws [AiContentBlocked] for a refusal or content filter and [AiMalformedResponse]
  /// when the reply cannot be read.
  LlmResponse parseChatResponse(TransportResponse response) {
    final json = decodeJsonObject(response.body);
    if (json == null) throw const AiMalformedResponse();
    final choices = json['choices'];
    if (choices is! List<Object?> || choices.isEmpty || choices.first is! Map<String, Object?>) throw const AiMalformedResponse();
    final choice = choices.first as Map<String, Object?>;
    final message = choice['message'];
    if (message is! Map<String, Object?>) throw const AiMalformedResponse();
    final finishRaw = choice['finish_reason'];
    final refusal = message['refusal'];
    if (finishRaw == 'content_filter' || (refusal is String && refusal.isNotEmpty)) throw const AiContentBlocked();
    final finish = switch (finishRaw) {
      'stop' => FinishReason.stop,
      'length' => FinishReason.length,
      _ => FinishReason.other,
    };
    final content = message['content'];
    final String text;
    if (content is String) {
      text = content;
    } else if (content is List<Object?>) {
      text = [
        for (final part in content)
          if (part is Map<String, Object?> && part['text'] is String) part['text']! as String,
      ].join();
    } else if (content == null && finish == FinishReason.length) {
      text = '';
    } else {
      throw const AiMalformedResponse();
    }
    return LlmResponse(json: text, usage: parseUsage(json['usage']), finish: finish, attempts: response.attempts);
  }

  /// `usage.prompt_tokens` and `usage.completion_tokens`, when both are present.
  LlmUsage? parseUsage(Object? usage) {
    if (usage is! Map<String, Object?>) return null;
    final input = jsonInt(usage['prompt_tokens']);
    final output = jsonInt(usage['completion_tokens']);
    if (input == null || output == null || input < 0 || output < 0) return null;
    return LlmUsage(inputTokens: input, outputTokens: output);
  }

  /// The `error` object of an OpenAI-style error body: lower-case `code` and `type`, and the
  /// message (read for classification only, never logged or kept).
  ({String code, String type, String message})? errorOf(TransportResponse response) {
    final json = decodeJsonObject(response.body);
    final error = json?['error'];
    if (error is! Map<String, Object?>) return null;
    String str(Object? v) => v is String ? v.toLowerCase() : (v is num ? '$v' : '');
    return (code: str(error['code']), type: str(error['type']), message: str(error['message']));
  }

  /// OpenAI error codes [VERIFY V-S5]: `insufficient_quota` → quota (also on 429, so it is not
  /// retried), `rate_limit_exceeded` → rate limited, `context_length_exceeded` → too large,
  /// `model_not_found` → model unavailable, `invalid_api_key` → key invalid, a content policy
  /// code → blocked, `unsupported_country_region_territory` → provider error; the status otherwise.
  @override
  AiFailure mapError(TransportResponse response) {
    final fallback = response.statusFailure(clock.now());
    final e = errorOf(response);
    if (e == null) return fallback;
    bool has(String c) => e.code == c || e.type == c;
    if (has('insufficient_quota') || has('billing_hard_limit_reached')) return const AiQuotaExceeded();
    if (has('context_length_exceeded') || has('string_above_max_length')) return const AiRequestTooLarge();
    if (has('model_not_found')) return const AiModelUnavailable();
    if (has('invalid_api_key')) return const AiKeyInvalid();
    if (has('content_policy_violation') || has('content_filter')) return const AiContentBlocked();
    if (has('unsupported_country_region_territory')) return AiProviderError(response.statusCode);
    if (has('rate_limit_exceeded')) {
      return fallback is AiRateLimited ? fallback : const AiRateLimited();
    }
    return fallback;
  }

  /// Parses an OpenAI-style `{"data": [{"id": …}, …]}` list; [listedModel] turns each entry into a
  /// model or skips it.
  @override
  ({List<AiModelInfo> models, String? next}) parseModels(Map<String, Object?> json) {
    final data = json['data'];
    if (data is! List<Object?>) throw const AiMalformedResponse();
    final models = <AiModelInfo>[];
    for (final entry in data) {
      if (entry is! Map<String, Object?>) continue;
      final id = entry['id'];
      if (id is! String || id.isEmpty) continue;
      final m = listedModel(id, entry);
      if (m != null) models.add(m);
    }
    return (models: models, next: null);
  }

  /// The model for one list entry, or null to skip it. The curated entry's capabilities win;
  /// otherwise [liveCapabilities].
  AiModelInfo? listedModel(String id, Map<String, Object?> entry) {
    final curated = curatedModel(id);
    if (curated != null) return AiModelInfo(id: id, displayName: curated.displayName, caps: curated.caps);
    final caps = liveCapabilities(id, entry);
    if (caps == null) return null;
    final name = entry['name'];
    return AiModelInfo(id: id, displayName: name is String && name.isNotEmpty ? name : id, caps: caps);
  }

  /// Capabilities of a listed model that is not curated, or null when it is not a chat model.
  ProviderCapabilities? liveCapabilities(String id, Map<String, Object?> entry) => ProviderCapabilities.conservative;
}

/// Whether [schema] meets OpenAI strict mode's structural rules: every object schema has
/// `additionalProperties: false` and lists every property in `required` [VERIFY V-S1].
bool isStrictCompatible(Map<String, Object?> schema) {
  bool check(Object? s) {
    if (s is! Map<String, Object?>) return true;
    final type = s['type'];
    final isObject = type == 'object' || (type is List<Object?> && type.contains('object'));
    final props = s['properties'];
    if (isObject) {
      if (s['additionalProperties'] != false) return false;
      final keys = props is Map<String, Object?> ? props.keys.toSet() : <String>{};
      final required = s['required'];
      final req = required is List<Object?> ? required.whereType<String>().toSet() : <String>{};
      if (!req.containsAll(keys)) return false;
    }
    if (props is Map<String, Object?> && !props.values.every(check)) return false;
    return check(s['items']);
  }

  return check(schema);
}

/// A copy of [schema] without [keywords] at any depth (property names are kept).
Map<String, Object?> stripKeywords(Map<String, Object?> schema, Set<String> keywords) {
  Object? walk(Object? v, {bool propertyMap = false}) {
    if (v is Map<String, Object?>) {
      return {
        for (final e in v.entries)
          if (propertyMap || !keywords.contains(e.key)) e.key: walk(e.value, propertyMap: !propertyMap && e.key == 'properties'),
      };
    }
    if (v is List<Object?>) return [for (final x in v) walk(x)];
    return v;
  }

  return walk(schema)! as Map<String, Object?>;
}
