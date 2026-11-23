// OWNER: AIS-09
//
// The OpenAI adapter (AI_STUDIO_PLAN D-48, D-50, D-66): `https://api.openai.com/v1`,
// `Authorization: Bearer` (added by the transport), `GET /models` for the key test and the live
// list, `POST /chat/completions` for sends. The curated list was recorded at implementation
// (2026-11) from the public model pages and is refreshed by AIS-40 each release [VERIFY V-S1, V-S2]:
//   https://platform.openai.com/docs/models
//   https://platform.openai.com/docs/api-reference/chat/create (max_completion_tokens, store)
//   https://platform.openai.com/docs/guides/reasoning (reasoning models take no temperature)

import '../contracts/capabilities.dart';
import '../contracts/model_info.dart';
import '../contracts/provider_id.dart';
import 'openai_compatible.dart';

/// OpenAI over the chat-completions API.
final class OpenAiProvider extends OpenAiCompatibleProvider {
  /// Creates the adapter over an OpenAI [transport].
  OpenAiProvider({required super.transport, super.liveModels, super.clock});

  /// Text models with native structured output and image input [VERIFY V-S1].
  static const ProviderCapabilities _schemaText = ProviderCapabilities(
    jsonSchema: true,
    jsonObject: true,
    imageInput: true,
    maxRequestBytes: 8 * 1024 * 1024,
    contextTokens: 400000,
    maxOutputTokens: 32768,
  );

  /// Audio-input chat models: `input_audio` WAV parts, no structured output, JSON from the prompt
  /// with our validator [VERIFY V-S2].
  static const ProviderCapabilities _audio = ProviderCapabilities(
    audioInput: true,
    maxRequestBytes: 8 * 1024 * 1024,
    contextTokens: 128000,
    maxOutputTokens: 16384,
  );

  /// Live-listed structured-output models that are not curated: the smallest context of the
  /// families (GPT-4o's) so a batch never overruns.
  static const ProviderCapabilities _liveSchemaText = ProviderCapabilities(
    jsonSchema: true,
    jsonObject: true,
    imageInput: true,
    maxRequestBytes: 8 * 1024 * 1024,
    contextTokens: 128000,
    maxOutputTokens: 16384,
  );

  /// The shipped curated models (D-48), refreshed by AIS-40.
  static const List<AiModelInfo> curated = [
    AiModelInfo(id: 'gpt-5-mini', displayName: 'GPT-5 mini', caps: _schemaText, curated: true),
    AiModelInfo(id: 'gpt-5', displayName: 'GPT-5', caps: _schemaText, curated: true),
    AiModelInfo(
      id: 'gpt-4.1-mini',
      displayName: 'GPT-4.1 mini',
      caps: ProviderCapabilities(
        jsonSchema: true,
        jsonObject: true,
        imageInput: true,
        maxRequestBytes: 8 * 1024 * 1024,
        contextTokens: 1047576,
        maxOutputTokens: 32768,
      ),
      curated: true,
    ),
    AiModelInfo(id: 'gpt-audio-mini', displayName: 'GPT Audio mini', caps: _audio, curated: true),
    AiModelInfo(id: 'gpt-audio', displayName: 'GPT Audio', caps: _audio, curated: true),
  ];

  @override
  AiProviderId get id => AiProviderId.openai;

  @override
  List<AiModelInfo> get curatedModels => curated;

  @override
  String get basePath => '/v1';

  /// OpenAI replaced `max_tokens` with `max_completion_tokens`; reasoning models accept only the
  /// new name [VERIFY V-S6].
  @override
  String get maxTokensField => 'max_completion_tokens';

  /// Keeps the completion out of OpenAI's stored completions [VERIFY V-S6].
  @override
  bool get sendsStoreFalse => true;

  /// The reasoning families (o-series, GPT-5) reject a non-default temperature [VERIFY].
  @override
  bool takesTemperature(String modelId) => !isReasoningModel(modelId);

  /// Whether [modelId] is of a reasoning family: `o1`, `o3`, `o4-mini`, `gpt-5…` (but not the
  /// `gpt-5-chat` aliases).
  static bool isReasoningModel(String modelId) {
    final id = modelId.toLowerCase();
    if (RegExp(r'^o\d').hasMatch(id)) return true;
    return id.startsWith('gpt-5') && !id.contains('-chat');
  }

  /// Live-listed models that are not curated: chat families only (no embeddings, speech, image,
  /// moderation, realtime or transcription models). Audio-preview models take audio; the GPT-4o,
  /// GPT-4.1, GPT-5 and o-series families have structured output; anything else is conservative.
  @override
  ProviderCapabilities? liveCapabilities(String id, Map<String, Object?> entry) {
    final m = id.toLowerCase();
    final chatFamily = m.startsWith('gpt-') || m.startsWith('chatgpt-') || RegExp(r'^o\d').hasMatch(m);
    if (!chatFamily) return null;
    const excluded = ['realtime', 'tts', 'transcribe', 'image', 'embedding', 'search', 'instruct', 'moderation', 'codex'];
    if (excluded.any(m.contains)) return null;
    if (m.contains('audio')) return _audio;
    final schemaFamily = m.startsWith('gpt-4o') || m.startsWith('gpt-4.1') || m.startsWith('gpt-5') || RegExp(r'^o[134]').hasMatch(m);
    return schemaFamily ? _liveSchemaText : ProviderCapabilities.conservative;
  }
}
