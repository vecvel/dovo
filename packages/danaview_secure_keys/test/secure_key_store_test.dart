// OWNER: AIS-11
//
// The SecureKeyStore contract (AIS plan D-46): argument rules, the last4 rule shared with the
// native stores, exceptions without accounts, InMemorySecureKeyStore's round trip, copies, clearing,
// keysLost-once and locked behaviour, and the clearing helpers useSecret / setText.

import 'dart:convert';
import 'dart:typed_data';

import 'package:danaview_secure_keys/danaview_secure_keys.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _bytes(String s) => Uint8List.fromList(utf8.encode(s));

Matcher _code(SecureKeyErrorCode code) => isA<SecureKeyStoreException>().having((e) => e.code, 'code', code);

void main() {
  group('rules', () {
    test('accounts are 1-64 characters of [a-z0-9._-]', () {
      for (final good in ['openai', 'anthropic', 'open.router', 'a_b-c', '0', 'z' * 64]) {
        expect(SecureKeyStore.isValidAccount(good), isTrue, reason: good);
      }
      for (final bad in ['', 'OpenAI', 'open ai', 'a/b', 'a' * 65, 'é', 'key\n']) {
        expect(SecureKeyStore.isValidAccount(bad), isFalse, reason: bad);
        expect(() => SecureKeyStore.checkAccount(bad), throwsA(_code(SecureKeyErrorCode.invalidArgument)));
      }
    });

    test('secrets are 1-4096 bytes', () {
      expect(SecureKeyStore.maxSecretBytes, 4096);
      expect(() => SecureKeyStore.checkSecret(Uint8List(0)), throwsA(_code(SecureKeyErrorCode.invalidArgument)));
      expect(() => SecureKeyStore.checkSecret(Uint8List(4097)), throwsA(_code(SecureKeyErrorCode.invalidArgument)));
      SecureKeyStore.checkSecret(Uint8List(1));
      SecureKeyStore.checkSecret(Uint8List(4096));
    });

    test('last4: the last four characters of eight or more, else empty (same vectors as RunnerTests)', () {
      expect(secureKeyLast4(_bytes('sk-proj-abcdWXYZ')), 'WXYZ');
      expect(secureKeyLast4(_bytes('12345678')), '5678');
      expect(secureKeyLast4(_bytes('1234567')), '');
      expect(secureKeyLast4(_bytes('')), '');
      expect(secureKeyLast4(_bytes('key-ünï-çødé')), 'çødé');
      expect(secureKeyLast4(Uint8List.fromList([0x61, 0x62, 0x63, 0x64, 0x65, 0x66, 0x67, 0xFF])), 'efg�');
    });

    test('exceptions and key infos never print an account secret or last4', () {
      const e = SecureKeyStoreException(SecureKeyErrorCode.locked, 'the device is locked');
      expect(e.toString(), 'SecureKeyStoreException(locked: the device is locked)');
      expect(const SecureKeyStoreException(SecureKeyErrorCode.internal).toString(), 'SecureKeyStoreException(internal)');
      final info = SecureKeyInfo(account: 'openai', last4: 'WXYZ', updatedAt: DateTime.utc(2026, 11, 23));
      expect(info.toString(), isNot(contains('WXYZ')));
      expect(info, SecureKeyInfo(account: 'openai', last4: 'WXYZ', updatedAt: DateTime.utc(2026, 11, 23)));
      expect(info.hashCode, SecureKeyInfo(account: 'openai', last4: 'WXYZ', updatedAt: DateTime.utc(2026, 11, 23)).hashCode);
    });
  });

  group('InMemorySecureKeyStore', () {
    late DateTime now;
    late InMemorySecureKeyStore store;

    setUp(() {
      now = DateTime.utc(2026, 11, 23, 10);
      store = InMemorySecureKeyStore(clock: () => now);
    });

    test('set / get / list / delete round trip, sorted by account', () async {
      expect(await store.status(), SecureKeyStoreStatus.ok);
      expect(await store.get('openai'), isNull);
      expect(await store.list(), isEmpty);

      await store.set('openai', _bytes('sk-proj-0000000000-ABCD'));
      now = now.add(const Duration(minutes: 1));
      await store.set('anthropic', _bytes('sk-ant-1111111111-WXYZ'));
      expect(utf8.decode((await store.get('openai'))!), 'sk-proj-0000000000-ABCD');
      expect(await store.list(), [
        SecureKeyInfo(account: 'anthropic', last4: 'WXYZ', updatedAt: DateTime.utc(2026, 11, 23, 10, 1)),
        SecureKeyInfo(account: 'openai', last4: 'ABCD', updatedAt: DateTime.utc(2026, 11, 23, 10)),
      ]);

      now = now.add(const Duration(minutes: 1));
      await store.set('openai', _bytes('sk-proj-2222222222-EFGH'));
      expect(store.length, 2);
      expect((await store.list()).last, SecureKeyInfo(account: 'openai', last4: 'EFGH', updatedAt: DateTime.utc(2026, 11, 23, 10, 2)));

      await store.delete('openai');
      await store.delete('openai');
      expect(await store.get('openai'), isNull);
      expect((await store.list()).map((k) => k.account), ['anthropic']);
    });

    test('keeps its own copies in and out', () async {
      final secret = _bytes('sk-proj-0000000000-ABCD');
      await store.set('openai', secret);
      secret.fillRange(0, secret.length, 0);
      final read = (await store.get('openai'))!;
      expect(utf8.decode(read), 'sk-proj-0000000000-ABCD');
      read.fillRange(0, read.length, 0);
      expect(utf8.decode((await store.get('openai'))!), 'sk-proj-0000000000-ABCD');
    });

    test('bad arguments fail as futures with invalidArgument', () async {
      await expectLater(store.set('Bad', _bytes('x')), throwsA(_code(SecureKeyErrorCode.invalidArgument)));
      await expectLater(store.set('openai', Uint8List(0)), throwsA(_code(SecureKeyErrorCode.invalidArgument)));
      await expectLater(store.get(''), throwsA(_code(SecureKeyErrorCode.invalidArgument)));
      await expectLater(store.delete('a b'), throwsA(_code(SecureKeyErrorCode.invalidArgument)));
    });

    test('a lost wrapping key wipes the store and is reported once', () async {
      await store.set('openai', _bytes('sk-proj-0000000000-ABCD'));
      store.simulateKeysLost();
      expect(await store.status(), SecureKeyStoreStatus.keysLost);
      expect(await store.status(), SecureKeyStoreStatus.ok);
      expect(await store.get('openai'), isNull);
      expect(await store.list(), isEmpty);
    });

    test('a locked device fails reads and writes with locked', () async {
      await store.set('openai', _bytes('sk-proj-0000000000-ABCD'));
      store.locked = true;
      await expectLater(store.get('openai'), throwsA(_code(SecureKeyErrorCode.locked)));
      await expectLater(store.list(), throwsA(_code(SecureKeyErrorCode.locked)));
      await expectLater(store.set('openai', _bytes('x')), throwsA(_code(SecureKeyErrorCode.locked)));
      store.locked = false;
      expect(utf8.decode((await store.get('openai'))!), 'sk-proj-0000000000-ABCD');
    });
  });

  group('clearing helpers', () {
    test('useSecret hands out the secret and clears it afterwards, also on failure', () async {
      final store = InMemorySecureKeyStore();
      await store.setText('openai', 'sk-proj-0000000000-ABCD');
      late Uint8List seen;
      final n = await store.useSecret('openai', (s) {
        seen = s;
        expect(utf8.decode(s), 'sk-proj-0000000000-ABCD');
        return s.length;
      });
      expect(n, 23);
      expect(seen.every((b) => b == 0), isTrue);

      await expectLater(
        store.useSecret<void>('openai', (s) {
          seen = s;
          throw StateError('send failed');
        }),
        throwsStateError,
      );
      expect(seen.every((b) => b == 0), isTrue);
      expect(await store.useSecret('missing', (s) => fail('not called')), isNull);
    });

    test('setText clears its encoded copy after saving', () async {
      final store = _RecordingStore();
      await store.setText('openai', 'sk-proj-0000000000-ABCD');
      expect(store.seenDuringSet, 'sk-proj-0000000000-ABCD');
      expect(store.lastBuffer!.every((b) => b == 0), isTrue);
    });
  });
}

/// Records the buffer passed to [set] (to check that setText clears it afterwards).
final class _RecordingStore implements SecureKeyStore {
  Uint8List? lastBuffer;
  String? seenDuringSet;

  @override
  Future<void> set(String account, Uint8List secret) async {
    lastBuffer = secret;
    seenDuringSet = utf8.decode(secret);
  }

  @override
  Future<Uint8List?> get(String account) async => null;

  @override
  Future<void> delete(String account) async {}

  @override
  Future<List<SecureKeyInfo>> list() async => const [];

  @override
  Future<SecureKeyStoreStatus> status() async => SecureKeyStoreStatus.ok;
}
