// OWNER: AIS-08
// EXTENDED: AIS-43 (image count and bytes for image parts, ARCH v1.2 §7.2 item 3)
//
// AiSendDisclosure and AiSendConsent: the disclosure-bound consent that only the send view may
// accept (AI_STUDIO_PLAN D-45, §3.6; ARCH v1.2 §7.2, rule 17: `AiSendConsent.accepted(` appears only
// in packages/danaview_ai_ui/lib/src/ai_send_view.dart).

import '../contracts/llm_request.dart';
import '../contracts/provider_id.dart';
import '../tokens/token_estimator.dart';
import 'send_ticket.dart';

final RegExp _sha256Hex = RegExp(r'^[0-9a-f]{64}$');

/// "What will be sent" (D-45), built from the prepared request bodies of one plan.
final class AiSendDisclosure {
  /// Creates a disclosure. Throws [ArgumentError] when [payloadSha256] is empty, holds a value that
  /// is not lower-case hex SHA-256 or holds duplicates, or a count is negative.
  AiSendDisclosure({
    required this.provider,
    required this.model,
    required this.actionLabel,
    required this.items,
    required this.characters,
    required this.estInputTokens,
    required this.maxOutputTokens,
    this.audioClips = 0,
    this.audioDurationUs = 0,
    this.audioBytes = 0,
    this.images = 0,
    this.imageBytes = 0,
    required List<String> payloadSha256,
    required this.totalBytes,
  })  : host = provider.host,
        payloadSha256 = List.unmodifiable(payloadSha256) {
    if (payloadSha256.isEmpty) throw ArgumentError('A disclosure covers at least one body.', 'payloadSha256');
    if (payloadSha256.toSet().length != payloadSha256.length) throw ArgumentError('Duplicate body hash.', 'payloadSha256');
    for (final h in payloadSha256) {
      if (!_sha256Hex.hasMatch(h)) throw ArgumentError('Not a lower-case hex SHA-256.', 'payloadSha256');
    }
    for (final (name, v) in [
      ('items', items),
      ('characters', characters),
      ('maxOutputTokens', maxOutputTokens),
      ('audioClips', audioClips),
      ('audioDurationUs', audioDurationUs),
      ('audioBytes', audioBytes),
      ('images', images),
      ('imageBytes', imageBytes),
      ('totalBytes', totalBytes),
    ]) {
      if (v < 0) throw ArgumentError.value(v, name, 'must not be negative');
    }
  }

  /// A disclosure whose hashes and byte total come from [requests] themselves, so it describes
  /// exactly the bytes that will be sent (§3.6). Throws [ArgumentError] when [requests] is empty,
  /// targets another provider, or holds the same body twice.
  factory AiSendDisclosure.forRequests({
    required AiProviderId provider,
    required String model,
    required String actionLabel,
    required List<PreparedRequest> requests,
    required int items,
    required int characters,
    required TokenEstimate estInputTokens,
    required int maxOutputTokens,
    int audioClips = 0,
    int audioDurationUs = 0,
    int audioBytes = 0,
    int images = 0,
    int imageBytes = 0,
  }) {
    if (requests.isEmpty) throw ArgumentError('A disclosure covers at least one body.', 'requests');
    if (requests.any((r) => r.provider != provider || r.host != provider.host)) {
      throw ArgumentError('Every request must go to ${provider.name}.', 'requests');
    }
    return AiSendDisclosure(
      provider: provider,
      model: model,
      actionLabel: actionLabel,
      items: items,
      characters: characters,
      estInputTokens: estInputTokens,
      maxOutputTokens: maxOutputTokens,
      audioClips: audioClips,
      audioDurationUs: audioDurationUs,
      audioBytes: audioBytes,
      images: images,
      imageBytes: imageBytes,
      payloadSha256: [for (final r in requests) r.sha256],
      totalBytes: requests.fold(0, (sum, r) => sum + r.bytes.length),
    );
  }

  /// The provider.
  final AiProviderId provider;

  /// The provider's host (D-66).
  final String host;

  /// The model id.
  final String model;

  /// The action as shown ("Clean up captions").
  final String actionLabel;

  /// Caption lines (or other items) sent.
  final int items;

  /// Characters of caption text sent.
  final int characters;

  /// Estimated input tokens with range (D-49).
  final TokenEstimate estInputTokens;

  /// The output cap per request.
  final int maxOutputTokens;

  /// Audio clips sent (D-50).
  final int audioClips;

  /// Their total length in µs.
  final int audioDurationUs;

  /// Their total raw bytes.
  final int audioBytes;

  /// Images sent (D-70a; deep indexing, V2-235).
  final int images;

  /// Their total raw bytes.
  final int imageBytes;

  /// One SHA-256 per body (one per batch).
  final List<String> payloadSha256;

  /// Total body bytes.
  final int totalBytes;

  /// Number of requests (batches).
  int get requests => payloadSha256.length;

  @override
  String toString() => 'AiSendDisclosure(${provider.name}, $requests bodies, $totalBytes bytes)';
}

/// The user's Send on an [AiSendDisclosure] (D-45). Only the send view constructs it (rule 17).
final class AiSendConsent {
  /// The user accepted [disclosure] at [at] by tapping Send.
  AiSendConsent.accepted(this.disclosure, DateTime at) : acceptedAt = at;

  /// What the user saw.
  final AiSendDisclosure disclosure;

  /// When Send was tapped.
  final DateTime acceptedAt;

  /// The hashes the transport may send.
  AiSendTicket get ticket => AiSendTicket.of(this);

  @override
  String toString() => 'AiSendConsent(${disclosure.provider.name}, ${disclosure.requests} bodies)';
}
