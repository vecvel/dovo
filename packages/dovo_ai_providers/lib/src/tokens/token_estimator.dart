// OWNER: AIS-08
// EXTENDED: AIS-43 (image parts: a per-provider token count per image, D-70a)
//
// Token estimates before a send (AI_STUDIO_PLAN D-49). Local only: provider count-token endpoints
// are never used, because they would send content before consent.

import 'dart:convert';
import 'dart:typed_data';

import '../contracts/llm_request.dart';
import '../contracts/provider_id.dart';

/// An estimate with its ±25 % range (D-49), as the disclosure shows it.
final class TokenEstimate {
  /// Creates an estimate of [tokens] with the range [low]…[high].
  const TokenEstimate({required this.tokens, required this.low, required this.high})
      : assert(low <= tokens && tokens <= high);

  /// An estimate of [tokens] with the D-49 tolerance.
  factory TokenEstimate.of(int tokens) => TokenEstimate(
        tokens: tokens,
        low: (tokens * (1 - TokenEstimator.tolerance)).floor(),
        high: (tokens * (1 + TokenEstimator.tolerance)).ceil(),
      );

  /// The point estimate.
  final int tokens;

  /// The lower end of the range.
  final int low;

  /// The upper end of the range.
  final int high;

  /// Adds two estimates.
  TokenEstimate operator +(TokenEstimate other) =>
      TokenEstimate(tokens: tokens + other.tokens, low: low + other.low, high: high + other.high);

  @override
  bool operator ==(Object other) => other is TokenEstimate && other.tokens == tokens && other.low == low && other.high == high;

  @override
  int get hashCode => Object.hash(tokens, low, high);

  @override
  String toString() => 'TokenEstimate($tokens, $low…$high)';
}

/// The D-49 heuristic:
/// - about 4 characters per token for Latin text (and for spaces, digits and punctuation);
/// - 1 token per CJK ideograph, kana or Hangul character;
/// - about 2.5 characters per token for other scripts (Arabic, Hebrew, Devanagari, Thai, Cyrillic,
///   Greek, …). D-49 says "about 2.5 per character"; read with the other two rules as characters
///   per token;
/// - 1 token per emoji or pictograph code point (joiners and variation selectors are free);
/// - plus a fixed per-request overhead, the system prompt and the schema;
/// - plus audio at a per-provider rate per second [VERIFY: Gemini documents 32 tokens/s; OpenAI
///   audio rates differ; AIS-40 checks both live].
final class TokenEstimator {
  /// Creates an estimator.
  const TokenEstimator({
    this.requestOverheadTokens = 16,
    this.audioTokensPerSecond = defaultAudioTokensPerSecond,
    this.imageTokensPerImage = defaultImageTokensPerImage,
  });

  /// The ±fraction the disclosure shows (D-49).
  static const double tolerance = 0.25;

  /// Audio tokens per second by provider [VERIFY]. Providers without audio input are absent.
  static const Map<AiProviderId, int> defaultAudioTokensPerSecond = {
    AiProviderId.gemini: 32,
    AiProviderId.openai: 32,
    AiProviderId.openrouter: 32,
  };

  /// The rate used for a provider not in the map (conservative: the highest known).
  static const int fallbackAudioTokensPerSecond = 32;

  /// Tokens per inline image by provider, for the 512 px thumbnails of deep indexing (D-70a)
  /// [VERIFY: AIS-53, AIS-40]: Gemini documents 258 per 768 px tile; OpenAI's high-detail 512 px
  /// image is 255 (85 base + one 170 tile), counted here as its 765 worst case; Anthropic's rule
  /// (width × height / 750) gives about 350 for 512 × 512.
  static const Map<AiProviderId, int> defaultImageTokensPerImage = {
    AiProviderId.gemini: 258,
    AiProviderId.openai: 765,
    AiProviderId.anthropic: 350,
  };

  /// The per-image count for a provider not in the map (conservative: the highest known).
  static const int fallbackImageTokensPerImage = 765;

  /// Tokens added to every request for message framing.
  final int requestOverheadTokens;

  /// Audio tokens per second by provider.
  final Map<AiProviderId, int> audioTokensPerSecond;

  /// Tokens per inline image by provider.
  final Map<AiProviderId, int> imageTokensPerImage;

  /// The point estimate of [text]'s tokens.
  int textTokens(String text) {
    var latin = 0;
    var dense = 0; // one token each
    var other = 0;
    for (final r in text.runes) {
      switch (_classOf(r)) {
        case _Script.latin:
          latin++;
        case _Script.dense:
          dense++;
        case _Script.other:
          other++;
        case _Script.free:
          break;
      }
    }
    return (latin / 4).ceil() + dense + (other / 2.5).ceil();
  }

  /// [text]'s estimate with its range.
  TokenEstimate estimateText(String text) => TokenEstimate.of(textTokens(text));

  /// Input tokens of a whole request: overhead, system prompt, schema, text parts and audio.
  TokenEstimate estimateRequest(LlmRequest request, {AiProviderId? provider}) {
    var tokens = requestOverheadTokens + textTokens(request.system) + textTokens(jsonEncode(request.schema.schema));
    for (final part in request.parts) {
      tokens += switch (part) {
        LlmTextPart(:final text) => textTokens(text),
        LlmWavAudioPart(:final wavBytes) => audioTokens(wavDurationUs(wavBytes), provider: provider),
        LlmImagePart() => imageTokens(provider: provider),
      };
    }
    return TokenEstimate.of(tokens);
  }

  /// Tokens of one inline image on [provider].
  int imageTokens({AiProviderId? provider}) =>
      (provider == null ? null : imageTokensPerImage[provider]) ?? fallbackImageTokensPerImage;

  /// Tokens of [durationUs] of audio on [provider].
  int audioTokens(int durationUs, {AiProviderId? provider}) {
    final rate = (provider == null ? null : audioTokensPerSecond[provider]) ?? fallbackAudioTokensPerSecond;
    return (durationUs * rate / 1000000).ceil();
  }

  /// The duration of a PCM WAV file in µs, from its `fmt ` byte rate and `data` size; for bytes
  /// without a readable header, 16 kHz s16 mono (32,000 bytes per second, D-50) is assumed.
  static int wavDurationUs(Uint8List wav) {
    const fallbackByteRate = 32000;
    if (wav.length < 12 || ascii.decode(wav.sublist(0, 4), allowInvalid: true) != 'RIFF' ||
        ascii.decode(wav.sublist(8, 12), allowInvalid: true) != 'WAVE') {
      return wav.length * 1000000 ~/ fallbackByteRate;
    }
    final view = ByteData.sublistView(wav);
    var byteRate = 0;
    var dataBytes = -1;
    var offset = 12;
    while (offset + 8 <= wav.length) {
      final id = ascii.decode(wav.sublist(offset, offset + 4), allowInvalid: true);
      final size = view.getUint32(offset + 4, Endian.little);
      final body = offset + 8;
      if (id == 'fmt ' && body + 12 <= wav.length) byteRate = view.getUint32(body + 8, Endian.little);
      if (id == 'data') {
        dataBytes = size.clamp(0, wav.length - body);
        break;
      }
      offset = body + size + (size.isOdd ? 1 : 0);
    }
    if (byteRate <= 0) byteRate = fallbackByteRate;
    if (dataBytes < 0) dataBytes = wav.length > 44 ? wav.length - 44 : 0;
    return dataBytes * 1000000 ~/ byteRate;
  }

  static _Script _classOf(int r) {
    // Zero-width joiner, variation selectors and emoji tag characters are free.
    if (r == 0x200D || (r >= 0xFE00 && r <= 0xFE0F) || (r >= 0xE0020 && r <= 0xE007F)) return _Script.free;
    if (r < 0x0250) return _Script.latin; // ASCII, Latin-1, Latin Extended-A/B
    if (r >= 0x1E00 && r <= 0x1EFF) return _Script.latin; // Latin Extended Additional
    if (r >= 0x2000 && r <= 0x206F) return _Script.latin; // general punctuation
    if (r >= 0x0300 && r <= 0x036F) return _Script.latin; // combining diacritics
    if ((r >= 0x1100 && r <= 0x11FF) || // Hangul Jamo
        (r >= 0x2E80 && r <= 0x2FDF) || // CJK radicals
        (r >= 0x3000 && r <= 0x303F) || // CJK punctuation
        (r >= 0x3040 && r <= 0x30FF) || // kana
        (r >= 0x3130 && r <= 0x318F) || // Hangul compatibility Jamo
        (r >= 0x3400 && r <= 0x4DBF) || // CJK Ext A
        (r >= 0x4E00 && r <= 0x9FFF) || // CJK unified
        (r >= 0xAC00 && r <= 0xD7AF) || // Hangul syllables
        (r >= 0xF900 && r <= 0xFAFF) || // CJK compatibility
        (r >= 0xFF00 && r <= 0xFFEF) || // full-width forms
        (r >= 0x20000 && r <= 0x3FFFF)) {
      return _Script.dense;
    }
    if ((r >= 0x1F000 && r <= 0x1FAFF) || (r >= 0x2600 && r <= 0x27BF) || (r >= 0x2B00 && r <= 0x2BFF)) {
      return _Script.dense; // emoji and pictographs
    }
    return _Script.other;
  }
}

enum _Script { latin, dense, other, free }
