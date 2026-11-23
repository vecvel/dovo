// OWNER: AIS-08
// EXTENDED: AIS-43 (LlmImagePart and LlmRequest.hasImages: image parts of D-70a, V2-227)
//
// LlmRequest and PreparedRequest: messages, schema, limits and the prepared bytes with their SHA-256
// (AI_STUDIO_PLAN D-48, §3.5). Preparing is pure and needs no key; the disclosure is built from the
// prepared bytes and the transport sends only bytes whose hash the consent carries.

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;

import '../json/json_schema_lite.dart';
import 'provider_id.dart';

/// One part of the user message: caption text as data, or a WAV clip (D-48, D-50).
sealed class LlmPart {
  const LlmPart();

  /// A text part.
  const factory LlmPart.text(String text) = LlmTextPart;

  /// A 16 kHz mono WAV clip; [label] (e.g. a short cue id `c3`) names it in the prompt.
  factory LlmPart.wavAudio(Uint8List wavBytes, {String? label}) = LlmWavAudioPart;

  /// An inline JPEG, PNG or WebP image (D-70a); [label] names it in the prompt.
  factory LlmPart.image(Uint8List imageBytes, {required String mimeType, String? label}) = LlmImagePart;
}

/// Text sent as data in the user message.
final class LlmTextPart extends LlmPart {
  /// Creates a text part.
  const LlmTextPart(this.text);

  /// The text.
  final String text;

  @override
  String toString() => 'LlmTextPart(${text.length} chars)';
}

/// An inline WAV clip (D-50). Only for models with `audioInput`.
final class LlmWavAudioPart extends LlmPart {
  /// Creates an audio part over an unmodifiable copy of [wavBytes].
  LlmWavAudioPart(Uint8List wavBytes, {this.label}) : wavBytes = Uint8List.fromList(wavBytes).asUnmodifiableView();

  /// The WAV file bytes.
  final Uint8List wavBytes;

  /// An optional label that ties the clip to an item of the text input.
  final String? label;

  @override
  String toString() => 'LlmWavAudioPart(${wavBytes.length} bytes)';
}

/// An inline image (D-70a; deep indexing sends 512 px JPEG thumbnails without EXIF, V2-235). Only
/// for models with `imageInput`. The bytes must start with the signature of [mimeType], so a part
/// can never carry other data under an image label.
final class LlmImagePart extends LlmPart {
  /// Creates an image part over an unmodifiable copy of [imageBytes]. Throws [ArgumentError] when
  /// [mimeType] is not one of [mimeTypes] or the bytes do not start with its signature.
  LlmImagePart(Uint8List imageBytes, {required this.mimeType, this.label})
      : imageBytes = Uint8List.fromList(imageBytes).asUnmodifiableView() {
    if (!mimeTypes.contains(mimeType)) throw ArgumentError.value(mimeType, 'mimeType', 'must be one of ${mimeTypes.join(', ')}');
    if (!_hasSignature(this.imageBytes, mimeType)) throw ArgumentError('The bytes are not a $mimeType image.', 'imageBytes');
  }

  /// The image types a part may carry.
  static const Set<String> mimeTypes = {'image/jpeg', 'image/png', 'image/webp'};

  /// The image file bytes.
  final Uint8List imageBytes;

  /// `image/jpeg`, `image/png` or `image/webp`.
  final String mimeType;

  /// An optional label that ties the image to an item of the text input.
  final String? label;

  static bool _hasSignature(Uint8List b, String mimeType) {
    bool startsWith(List<int> sig, [int at = 0]) {
      if (b.length < at + sig.length) return false;
      for (var i = 0; i < sig.length; i++) {
        if (b[at + i] != sig[i]) return false;
      }
      return true;
    }

    return switch (mimeType) {
      'image/jpeg' => startsWith(const [0xff, 0xd8, 0xff]),
      'image/png' => startsWith(const [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a]),
      'image/webp' => startsWith(const [0x52, 0x49, 0x46, 0x46]) && startsWith(const [0x57, 0x45, 0x42, 0x50], 8),
      _ => false,
    };
  }

  @override
  String toString() => 'LlmImagePart($mimeType, ${imageBytes.length} bytes)';
}

/// A provider-neutral request for one contract call (D-48, D-51).
final class LlmRequest {
  /// Creates a request.
  LlmRequest({
    required this.contractId,
    required this.system,
    required List<LlmPart> parts,
    required this.schema,
    this.temperature = 0.2,
    required this.maxOutputTokens,
  }) : parts = List.unmodifiable(parts) {
    if (parts.isEmpty) throw ArgumentError.value(parts.length, 'parts', 'needs at least one part');
    if (maxOutputTokens <= 0) throw ArgumentError.value(maxOutputTokens, 'maxOutputTokens');
    if (temperature < 0 || temperature > 2) throw ArgumentError.value(temperature, 'temperature');
  }

  /// The versioned contract id, e.g. `dv.cleanup.v1`.
  final String contractId;

  /// The fixed system prompt of the contract.
  final String system;

  /// The user message parts.
  final List<LlmPart> parts;

  /// The output schema.
  final JsonSchemaSpec schema;

  /// Sampling temperature (0.2 by default).
  final double temperature;

  /// The output token cap.
  final int maxOutputTokens;

  /// Whether any part is audio.
  bool get hasAudio => parts.any((p) => p is LlmWavAudioPart);

  /// Whether any part is an image (D-70a).
  bool get hasImages => parts.any((p) => p is LlmImagePart);

  @override
  String toString() => 'LlmRequest($contractId, ${parts.length} parts)';
}

/// The exact bytes of one request, before any key is added (D-48, §3.5).
///
/// The body hash is computed here, from the bytes, so the hash in a disclosure always describes
/// these bytes. Headers may not carry a key, and the path may not carry a query key (D-47).
final class PreparedRequest {
  /// Prepares a request to [provider]'s host. Throws [ArgumentError] when [headers] name a key
  /// header or [path] is not an absolute path or holds a `key` query parameter.
  PreparedRequest({
    required this.provider,
    required this.modelId,
    required this.path,
    required Map<String, String> headers,
    required Uint8List bytes,
    this.method = 'POST',
    this.contractId,
    String? host,
  })  : host = host ?? provider.host,
        headers = Map.unmodifiable({for (final e in headers.entries) e.key.toLowerCase(): e.value}),
        bytes = Uint8List.fromList(bytes).asUnmodifiableView(),
        sha256 = sha256Hex(bytes) {
    if (!path.startsWith('/') || path.contains('#')) throw ArgumentError.value(path, 'path', 'must be an absolute path');
    final uri = Uri.parse(path);
    if (uri.queryParameters.keys.any((k) => k.toLowerCase() == 'key')) {
      throw ArgumentError('A key never goes in the URL (D-47).', 'path');
    }
    for (final name in this.headers.keys) {
      if (ApiKeyHeader.names.contains(name)) throw ArgumentError('Header `$name` would carry a key; the transport adds it.', 'headers');
      if (name == 'cookie' || name == 'host' || name == 'user-agent') {
        throw ArgumentError('Header `$name` is set by the transport only.', 'headers');
      }
    }
    if (method != 'POST' && method != 'GET') throw ArgumentError.value(method, 'method');
  }

  /// A JSON body helper: canonical UTF-8 encoding of [json] with `content-type: application/json`.
  factory PreparedRequest.json({
    required AiProviderId provider,
    required String modelId,
    required String path,
    required Object json,
    Map<String, String> headers = const {},
    String? contractId,
  }) =>
      PreparedRequest(
        provider: provider,
        modelId: modelId,
        path: path,
        headers: {'content-type': 'application/json', ...headers},
        bytes: Uint8List.fromList(utf8.encode(jsonEncode(json))),
        contractId: contractId,
      );

  /// The provider the bytes are for.
  final AiProviderId provider;

  /// The host the request goes to (the provider's host unless an adapter bug says otherwise; the
  /// transport refuses anything but the provider's own allow-listed host).
  final String host;

  /// The model id the body names.
  final String modelId;

  /// The contract the body carries, if any.
  final String? contractId;

  /// `POST` (sends) or `GET`.
  final String method;

  /// Path and query, without host, e.g. `/v1/chat/completions`.
  final String path;

  /// Lower-case headers without any key, cookie, host or user agent.
  final Map<String, String> headers;

  /// The body bytes (unmodifiable).
  final Uint8List bytes;

  /// Lower-case hex SHA-256 of [bytes].
  final String sha256;

  /// The SHA-256 of [bytes] as lower-case hex.
  static String sha256Hex(List<int> bytes) => crypto.sha256.convert(bytes).toString();

  @override
  String toString() => 'PreparedRequest(${provider.name} $method, ${bytes.length} bytes, sha256 ${sha256.substring(0, 12)}…)';
}
