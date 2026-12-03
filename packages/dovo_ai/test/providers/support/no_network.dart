// OWNER: AIS-08
//
// The no-network guard every AI package test runs under: no non-loopback host (AI_STUDIO_PLAN §3.10,
// §5.1 rule 4). `installNoNetwork()` sets global HttpOverrides and IOOverrides whose connections to
// any host other than 127.0.0.1, ::1 or localhost are recorded and refused with
// [NoNetworkViolation], and adds a tearDown that fails the test if any was attempted.

import 'dart:io';

import 'package:test/test.dart';

/// Thrown (and recorded) when a test tries to reach a non-loopback host.
final class NoNetworkViolation extends StateError {
  /// Creates the violation for [host].
  NoNetworkViolation(this.host) : super('A test tried to reach a non-loopback host: $host');

  /// The host that was refused.
  final String host;
}

final List<NoNetworkViolation> _violations = [];

/// Whether [host] is loopback.
bool isLoopbackHost(String host) => host == '127.0.0.1' || host == '::1' || host == 'localhost' || host == '[::1]';

/// Returns and clears the violations recorded so far (for tests that provoke one on purpose).
List<NoNetworkViolation> takeNoNetworkViolations() {
  final out = List<NoNetworkViolation>.of(_violations);
  _violations.clear();
  return out;
}

/// Installs the guard for the current test file. Call it first in `main()`.
void installNoNetwork() {
  HttpOverrides.global = _NoNetworkHttpOverrides();
  IOOverrides.global = _NoNetworkIOOverrides();
  tearDown(() {
    final v = takeNoNetworkViolations();
    expect(v.map((e) => e.host), isEmpty, reason: 'tests must not reach a non-loopback host');
  });
}

/// Whether the guard is installed.
bool get noNetworkInstalled => HttpOverrides.current is _NoNetworkHttpOverrides && IOOverrides.current is _NoNetworkIOOverrides;

Never _refuse(Object? host) {
  final v = NoNetworkViolation('$host');
  _violations.add(v);
  throw v;
}

String _hostOf(Object? host) => host is InternetAddress ? host.address : '$host';

final class _NoNetworkHttpOverrides extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) {
    final client = super.createHttpClient(context);
    client.connectionFactory = (uri, proxyHost, proxyPort) {
      final host = proxyHost ?? uri.host;
      final port = proxyPort ?? uri.port;
      if (!isLoopbackHost(host)) _refuse(host);
      if (uri.scheme == 'https' && proxyHost == null) return SecureSocket.startConnect(host, port, context: context);
      return Socket.startConnect(host, port);
    };
    return client;
  }
}

final class _NoNetworkIOOverrides extends IOOverrides {
  @override
  Future<Socket> socketConnect(dynamic host, int port, {dynamic sourceAddress, int sourcePort = 0, Duration? timeout}) {
    if (!isLoopbackHost(_hostOf(host))) _refuse(_hostOf(host));
    return super.socketConnect(host, port, sourceAddress: sourceAddress, sourcePort: sourcePort, timeout: timeout);
  }

  @override
  Future<ConnectionTask<Socket>> socketStartConnect(dynamic host, int port, {dynamic sourceAddress, int sourcePort = 0}) {
    if (!isLoopbackHost(_hostOf(host))) _refuse(_hostOf(host));
    return super.socketStartConnect(host, port, sourceAddress: sourceAddress, sourcePort: sourcePort);
  }
}
