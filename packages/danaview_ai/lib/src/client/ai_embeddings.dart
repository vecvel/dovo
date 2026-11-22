// OWNER: AIS-43
//
// Embeddings for the shared client (AI_STUDIO_PLAN §7.1 D-70a, §7.8 D-70i; ARCH v1.2 §7.1): the
// request (texts or images), the result vectors and the AiEmbedder a provider binding may carry.
// Embedding bodies are planned, disclosed and consented exactly like contract calls (§7.2).

import 'dart:typed_data';

import 'package:danaview_ai_providers/danaview_ai_providers.dart';

/// One embeddings call: either texts or images, never both (D-70a: `embed(texts | images)`).
final class AiEmbedRequest {
  /// Embeds [texts] (deep-index descriptions, a search question). Throws [ArgumentError] when it is
  /// empty or holds an empty text.
  AiEmbedRequest.texts(List<String> texts)
      : inputs = List.unmodifiable([for (final t in texts) LlmTextPart(t)]),
        hasImages = false {
    if (texts.isEmpty) throw ArgumentError('An embeddings call needs at least one input.', 'texts');
    if (texts.any((t) => t.isEmpty)) throw ArgumentError('An embeddings input must not be empty.', 'texts');
  }

  /// Embeds [images] (JPEG, PNG or WebP parts). Throws [ArgumentError] when it is empty.
  AiEmbedRequest.images(List<LlmImagePart> images)
      : inputs = List.unmodifiable(images),
        hasImages = true {
    if (images.isEmpty) throw ArgumentError('An embeddings call needs at least one input.', 'images');
  }

  /// The inputs, each an [LlmTextPart] or each an [LlmImagePart].
  final List<LlmPart> inputs;

  /// Whether the inputs are images.
  final bool hasImages;

  /// Number of inputs (one vector each).
  int get length => inputs.length;

  /// Characters of text input.
  int get characters => inputs.fold(0, (sum, p) => sum + (p is LlmTextPart ? p.text.length : 0));

  /// Bytes of image input.
  int get imageBytes => inputs.fold(0, (sum, p) => sum + (p is LlmImagePart ? p.imageBytes.length : 0));

  @override
  String toString() => 'AiEmbedRequest(${hasImages ? 'images' : 'texts'}: $length)';
}

/// The vectors of one embeddings call, in input order.
final class AiEmbedResult {
  /// Creates a result over unmodifiable copies of [vectors].
  AiEmbedResult(List<Float32List> vectors, {this.usage})
      : vectors = List.unmodifiable([for (final v in vectors) Float32List.fromList(v).asUnmodifiableView()]);

  /// One vector per input.
  final List<Float32List> vectors;

  /// Provider-reported usage, if any (D-49).
  final LlmUsage? usage;

  @override
  String toString() => 'AiEmbedResult(${vectors.length} vectors)';
}

/// The embeddings endpoint of one provider (D-70a). Like [LlmProvider], preparing is pure and needs
/// no key, and sending only sends bytes whose hash the ticket carries.
abstract interface class AiEmbedder {
  /// The provider.
  AiProviderId get id;

  /// Builds the exact body for [request] on [modelId]. Pure, no key, no I/O.
  PreparedRequest prepareEmbed(String modelId, AiEmbedRequest request);

  /// Sends [prepared], whose hash [ticket] must carry, and parses the vectors. Throws [AiFailure].
  Future<AiEmbedResult> sendEmbed(ApiKey key, PreparedRequest prepared, AiSendTicket ticket, {CancelToken? cancel});
}
