// OWNER: AIS-08
//
// AiProviderId: the five providers, their allow-listed hosts (D-66) and the header each one takes
// its key in (D-47). AI_STUDIO_PLAN D-48, D-66.

/// How a provider expects its API key: always a header, never a URL parameter (D-47).
enum ApiKeyHeader {
  /// `Authorization: Bearer <key>` (OpenAI, OpenRouter, xAI).
  bearer('authorization'),

  /// `x-api-key: <key>` (Anthropic).
  xApiKey('x-api-key'),

  /// `x-goog-api-key: <key>` (Gemini).
  xGoogApiKey('x-goog-api-key');

  const ApiKeyHeader(this.name);

  /// The lower-case header name.
  final String name;

  /// The header value for [secret].
  String valueFor(String secret) => this == bearer ? 'Bearer $secret' : secret;

  /// Every header name that can carry a key; prepared requests may contain none of them.
  static final Set<String> names = {for (final h in values) h.name};
}

/// The five bring-your-own-key providers of AI Studio (D-48). There are no others and no custom
/// base URLs (D-66).
enum AiProviderId {
  /// Google Gemini API.
  gemini('generativelanguage.googleapis.com', 'Gemini', ApiKeyHeader.xGoogApiKey),

  /// OpenAI.
  openai('api.openai.com', 'OpenAI', ApiKeyHeader.bearer),

  /// Anthropic Claude.
  anthropic('api.anthropic.com', 'Anthropic', ApiKeyHeader.xApiKey),

  /// OpenRouter.
  openrouter('openrouter.ai', 'OpenRouter', ApiKeyHeader.bearer),

  /// xAI Grok.
  xai('api.x.ai', 'xAI', ApiKeyHeader.bearer);

  const AiProviderId(this.host, this.displayName, this.keyHeader);

  /// The only host Danaview contacts for this provider (D-66).
  final String host;

  /// The provider's name as shown in the UI.
  final String displayName;

  /// The header the key goes in.
  final ApiKeyHeader keyHeader;

  /// The provider with [name] (`AiProviderId.name`), or null.
  static AiProviderId? tryParse(String name) {
    for (final p in values) {
      if (p.name == name) return p;
    }
    return null;
  }
}
