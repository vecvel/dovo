// OWNER: AIS-08
//
// HostAllowList: the five provider hosts plus the debug/test loopback override (AI_STUDIO_PLAN D-66,
// ARCH v1.2 V2-222). The package cannot see Flutter's kReleaseMode, so the app passes
// `allowLoopback: !kReleaseMode` (AIS-37); with it false, the override is ignored.

import '../contracts/ai_failure.dart';
import '../contracts/provider_id.dart';

/// Where requests may go (D-66).
final class HostAllowList {
  /// Creates the allow-list. [loopbackOverride] (`127.0.0.1:<port>`, `[::1]:<port>` or
  /// `localhost:<port>`) reroutes every provider to a loopback fake server, but only when
  /// [allowLoopback] is true; any other value is refused with [ArgumentError].
  HostAllowList({this.allowLoopback = false, String? loopbackOverride})
      : loopbackOverride = (loopbackOverride == null || loopbackOverride.isEmpty) ? null : loopbackOverride {
    final o = this.loopbackOverride;
    if (o != null && !_isLoopbackAuthority(o)) {
      throw ArgumentError.value(o, 'loopbackOverride', 'must be a loopback host:port');
    }
  }

  /// The allow-list with the override from `--dart-define=DANAVIEW_AI_FAKE_HOST=127.0.0.1:<port>`.
  factory HostAllowList.fromEnvironment({required bool allowLoopback}) =>
      HostAllowList(allowLoopback: allowLoopback, loopbackOverride: const String.fromEnvironment(fakeHostDefine));

  /// The dart-define that names the loopback fake server (D-66).
  static const String fakeHostDefine = 'DANAVIEW_AI_FAKE_HOST';

  /// Exactly the five provider hosts (D-66).
  static final Set<String> providerHosts = {for (final p in AiProviderId.values) p.host};

  /// Whether the loopback override may be honoured (`!kReleaseMode`, passed in by the app).
  final bool allowLoopback;

  /// The loopback `host:port`, if one was given.
  final String? loopbackOverride;

  /// Whether requests are rerouted to the loopback fake.
  bool get reroutesToLoopback => allowLoopback && loopbackOverride != null;

  /// Whether [host] is one of the five provider hosts.
  bool allows(String host) => providerHosts.contains(host.toLowerCase());

  /// The URL for [path] on [host]: `https://<host><path>`, or, when rerouted,
  /// `http://<loopback>/<host><path>` so the fake server sees which provider was meant. Throws
  /// [AiHostNotAllowed] for any host outside the allow-list, before anything connects.
  Uri resolve(String host, String path) {
    if (!allows(host)) throw const AiHostNotAllowed();
    if (!path.startsWith('/')) throw ArgumentError.value(path, 'path', 'must be absolute');
    final o = loopbackOverride;
    if (allowLoopback && o != null) return Uri.parse('http://$o/${host.toLowerCase()}$path');
    return Uri.parse('https://${host.toLowerCase()}$path');
  }

  /// Whether [uri] is a URL this allow-list could have produced (checked again just before a
  /// connection opens).
  bool permits(Uri uri) {
    if (uri.scheme == 'https') return allows(uri.host) && uri.port == 443;
    if (uri.scheme == 'http') return reroutesToLoopback && _isLoopbackHost(uri.host);
    return false;
  }

  static bool _isLoopbackHost(String host) => host == '127.0.0.1' || host == '::1' || host == 'localhost';

  static final RegExp _loopbackAuthority = RegExp(r'^(?:127\.0\.0\.1|localhost|\[::1\]):(\d{1,5})$');

  static bool _isLoopbackAuthority(String authority) {
    final m = _loopbackAuthority.firstMatch(authority);
    if (m == null) return false;
    final port = int.parse(m[1]!);
    return port > 0 && port < 65536;
  }

  @override
  String toString() => 'HostAllowList(loopback: $reroutesToLoopback)';
}
