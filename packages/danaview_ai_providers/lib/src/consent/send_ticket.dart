// OWNER: AIS-08
//
// AiSendTicket: the payload hashes the transport may send (AI_STUDIO_PLAN D-45, §3.5; ARCH v1.2 §7.2
// item 4). A ticket exists only for an accepted consent, so a body is sendable only if the user saw
// a disclosure built from exactly those bytes and tapped Send.

import '../contracts/provider_id.dart';
import 'ai_send_consent.dart';

/// The set of body hashes one accepted [AiSendConsent] covers, for one provider.
final class AiSendTicket {
  /// The ticket of [consent]: its provider and the SHA-256 of every disclosed body.
  AiSendTicket.of(AiSendConsent consent)
      : provider = consent.disclosure.provider,
        hashes = Set.unmodifiable(consent.disclosure.payloadSha256),
        acceptedAt = consent.acceptedAt;

  /// The provider the bodies may go to.
  final AiProviderId provider;

  /// Lower-case hex SHA-256 of each body the user consented to.
  final Set<String> hashes;

  /// When the user tapped Send.
  final DateTime acceptedAt;

  /// Whether a body with [sha256] to [to] is covered.
  bool covers(AiProviderId to, String sha256) => to == provider && hashes.contains(sha256);

  @override
  String toString() => 'AiSendTicket(${provider.name}, ${hashes.length} bodies)';
}
