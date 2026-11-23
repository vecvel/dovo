// OWNER: AIS-11
//
// The example app round-trips (AIS-11 acceptance): Dart -> Pigeon -> iOS Keychain and back, on the
// simulator. Run from example/ with
//
//   flutter test integration_test/round_trip_test.dart -d <simulator id>
//
// Only throwaway accounts under `example.` are written, and every test removes them.

import 'dart:convert';
import 'dart:typed_data';

import 'package:danaview_secure_keys/danaview_secure_keys.dart';
import 'package:danaview_secure_keys_example/main.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

Uint8List _bytes(String s) => Uint8List.fromList(utf8.encode(s));

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  final store = SecureKeyStore();
  const a = 'example.alpha';
  const b = 'example.beta';

  Future<void> cleanUp() async {
    for (final account in [a, b, exampleAccount]) {
      await store.delete(account);
    }
  }

  setUp(cleanUp);
  tearDown(cleanUp);

  testWidgets('set / get / list / delete round trip through the Keychain', (tester) async {
    expect(await store.status(), SecureKeyStoreStatus.ok);
    expect(await store.get(a), isNull);

    final before = DateTime.now().toUtc().subtract(const Duration(seconds: 2));
    await store.set(a, _bytes('sk-alpha-0000000000-ABCD'));
    await store.setText(b, 'short');
    final read = await store.get(a);
    expect(read, isNotNull);
    expect(utf8.decode(read!), 'sk-alpha-0000000000-ABCD');

    final listed = (await store.list()).where((k) => k.account.startsWith('example.')).toList();
    expect(listed.map((k) => k.account), [a, b]);
    expect(listed[0].last4, 'ABCD');
    expect(listed[1].last4, '', reason: 'a secret shorter than eight characters is never half revealed');
    expect(listed[0].updatedAt.isAfter(before), isTrue);
    expect(listed[0].updatedAt.isUtc, isTrue);

    // Replace keeps one item and updates the secret and last4.
    await store.set(a, _bytes('sk-alpha-1111111111-EFGH'));
    expect(utf8.decode((await store.get(a))!), 'sk-alpha-1111111111-EFGH');
    expect((await store.list()).where((k) => k.account == a).single.last4, 'EFGH');

    // useSecret clears the buffer it handed out.
    late Uint8List seen;
    final length = await store.useSecret(a, (s) {
      seen = s;
      return s.length;
    });
    expect(length, 24);
    expect(seen.every((byte) => byte == 0), isTrue);

    await store.delete(a);
    await store.delete(a); // a missing key is not an error
    expect(await store.get(a), isNull);
    expect((await store.list()).where((k) => k.account == a), isEmpty);
    expect(await store.useSecret(a, (s) => 1), isNull);
  });

  testWidgets('bad arguments never reach the Keychain', (tester) async {
    await expectLater(
      store.set('Bad Account', _bytes('x')),
      throwsA(isA<SecureKeyStoreException>().having((e) => e.code, 'code', SecureKeyErrorCode.invalidArgument)),
    );
    await expectLater(
      store.set(a, Uint8List(0)),
      throwsA(isA<SecureKeyStoreException>().having((e) => e.code, 'code', SecureKeyErrorCode.invalidArgument)),
    );
  });

  testWidgets('the example app round-trips', (tester) async {
    await tester.pumpWidget(const SecureKeysExampleApp());
    expect(find.text('not run'), findsOneWidget);
    await tester.tap(find.byKey(const Key('run')));
    for (var i = 0; i < 50 && find.text('round trip ok').evaluate().isEmpty; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('round trip ok'), findsOneWidget);
    expect(await store.get(exampleAccount), isNull);
  });
}
