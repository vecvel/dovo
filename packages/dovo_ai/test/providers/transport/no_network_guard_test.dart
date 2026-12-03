// OWNER: AIS-08
//
// The no-network guard itself (AI_STUDIO_PLAN §5.1 rule 4): non-loopback hosts are refused and
// recorded, loopback works, and every providers test file installs the guard.

import 'dart:io';

import 'package:test/test.dart';

import '../support/no_network.dart';

void main() {
  installNoNetwork();

  test('the guard is installed', () => expect(noNetworkInstalled, isTrue));

  test('HttpClient to a non-loopback host is refused before any DNS or socket', () async {
    final client = HttpClient();
    await expectLater(() => client.getUrl(Uri.parse('https://example.com/')), throwsA(isA<NoNetworkViolation>()));
    client.close(force: true);
    expect(takeNoNetworkViolations().map((v) => v.host), ['example.com']);
  });

  test('Socket.connect to a non-loopback host is refused', () async {
    await expectLater(() => Socket.connect('93.184.216.34', 80), throwsA(isA<NoNetworkViolation>()));
    expect(takeNoNetworkViolations().single.host, '93.184.216.34');
  });

  test('loopback still works', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) => r.response
      ..write('ok')
      ..close());
    final client = HttpClient();
    final res = await (await client.getUrl(Uri.parse('http://127.0.0.1:${server.port}/'))).close();
    expect(res.statusCode, 200);
    await res.drain<void>();
    client.close(force: true);
    await server.close(force: true);
  });

  test('every providers test file installs the guard', () {
    final files = Directory('test/providers')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('_test.dart'))
        .map((f) => f.path.replaceAll(r'\', '/'))
        .toList()
      ..sort();
    expect(files, isNotEmpty);
    final missing = [
      for (final f in files)
        if (!RegExp(r'^\s*installNoNetwork\(\);', multiLine: true).hasMatch(File(f).readAsStringSync())) f,
    ];
    expect(missing, isEmpty, reason: 'call installNoNetwork() first in main() (AI_STUDIO_PLAN §5.1 rule 4)');
  });
}
