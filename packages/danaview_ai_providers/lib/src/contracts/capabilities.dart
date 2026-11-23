// OWNER: AIS-08
//
// Provider capability flags: text, audio, JSON schema, image input, embeddings (AI_STUDIO_PLAN D-48,
// D-70a; ARCH v1.2 V2-204).

/// What one model of a provider can do (D-48). `imageInput` and `embeddings` are the D-70a
/// additions (V2-204); AIS-43 uses them.
final class ProviderCapabilities {
  /// Creates capability flags; every flag but [text] defaults to false.
  const ProviderCapabilities({
    this.text = true,
    this.audioInput = false,
    this.jsonSchema = false,
    this.jsonObject = false,
    this.streaming = false,
    this.imageInput = false,
    this.embeddings = false,
    this.maxRequestBytes = 4 * 1024 * 1024,
    this.contextTokens = 32000,
    this.maxOutputTokens = 4096,
  })  : assert(maxRequestBytes > 0),
        assert(contextTokens > 0),
        assert(maxOutputTokens > 0);

  /// Conservative defaults for an unknown model id: text only, no schema (D-48).
  static const ProviderCapabilities conservative = ProviderCapabilities();

  /// Text input and output (every model).
  final bool text;

  /// Accepts inline WAV audio parts (D-50).
  final bool audioInput;

  /// Native structured output with a JSON Schema.
  final bool jsonSchema;

  /// JSON mode without a schema.
  final bool jsonObject;

  /// Streaming responses (declared, unused in 1.2.0).
  final bool streaming;

  /// Accepts inline image parts (D-70a).
  final bool imageInput;

  /// Offers an embeddings endpoint (D-70a).
  final bool embeddings;

  /// The largest request body Danaview sends to this model.
  final int maxRequestBytes;

  /// The model's context window in tokens.
  final int contextTokens;

  /// The largest output cap Danaview asks for.
  final int maxOutputTokens;

  /// A copy with the given fields replaced.
  ProviderCapabilities copyWith({
    bool? text,
    bool? audioInput,
    bool? jsonSchema,
    bool? jsonObject,
    bool? streaming,
    bool? imageInput,
    bool? embeddings,
    int? maxRequestBytes,
    int? contextTokens,
    int? maxOutputTokens,
  }) =>
      ProviderCapabilities(
        text: text ?? this.text,
        audioInput: audioInput ?? this.audioInput,
        jsonSchema: jsonSchema ?? this.jsonSchema,
        jsonObject: jsonObject ?? this.jsonObject,
        streaming: streaming ?? this.streaming,
        imageInput: imageInput ?? this.imageInput,
        embeddings: embeddings ?? this.embeddings,
        maxRequestBytes: maxRequestBytes ?? this.maxRequestBytes,
        contextTokens: contextTokens ?? this.contextTokens,
        maxOutputTokens: maxOutputTokens ?? this.maxOutputTokens,
      );

  @override
  bool operator ==(Object other) =>
      other is ProviderCapabilities &&
      other.text == text &&
      other.audioInput == audioInput &&
      other.jsonSchema == jsonSchema &&
      other.jsonObject == jsonObject &&
      other.streaming == streaming &&
      other.imageInput == imageInput &&
      other.embeddings == embeddings &&
      other.maxRequestBytes == maxRequestBytes &&
      other.contextTokens == contextTokens &&
      other.maxOutputTokens == maxOutputTokens;

  @override
  int get hashCode => Object.hash(text, audioInput, jsonSchema, jsonObject, streaming, imageInput, embeddings,
      maxRequestBytes, contextTokens, maxOutputTokens);

  @override
  String toString() => 'ProviderCapabilities(text: $text, audio: $audioInput, jsonSchema: $jsonSchema, '
      'jsonObject: $jsonObject, image: $imageInput, embeddings: $embeddings, maxRequestBytes: $maxRequestBytes, '
      'context: $contextTokens, maxOutput: $maxOutputTokens)';
}
