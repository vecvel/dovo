// OWNER: AIS-11
//
// PlatformSecureKeyStore over the Pigeon channels, against a fake native side that follows the
// contract of pigeons/secure_keys_api.dart (mock message handlers with the generated codec): the
// round trip, argument checks before anything is sent, the native error codes, a missing plugin
// and keysLost from the Android side.

import 'dart:convert';
import 'dart:typed_data';

import 'package:danaview_secure_keys/danaview_secure_keys.dart';
import 'package:danaview_secure_keys/src/pigeon/secure_keys_api.g.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _prefix = 'dev.flutter.pigeon.danaview_secure_keys.SecureKeysHostApi.';
const _methods = ['set', 'get', 'delete', 'list', 'status'];

Uint8List _bytes(String s) => Uint8List.fromList(utf8.encode(s));

Matcher _code(SecureKeyErrorCode code) => isA<SecureKeyStoreException>().having((e) => e.code, 'code', code);

/// A native side in Dart: keys in a map, with switchable failures.
class _FakeNative {
  final Map<String, (Uint8List, int)> keys = {};
  final List<String> calls = [];
  String? failWith;
  SecureKeysStatusMsg status = SecureKeysStatusMsg.ok;
  int clockMs = 1800000000000;

  Object? handle(String method, List<Object?> args) {
    calls.add(method);
    if (failWith case final code?) return <Object?>[code, 'native failure', null];
    switch (method) {
      case 'set':
        final secret = args[1]! as Uint8List;
        keys[args[0]! as String] = (Uint8List.fromList(secret), clockMs);
        return <Object?>[null];
      case 'get':
        return <Object?>[keys[args[0]! as String]?.$1];
      case 'delete':
        keys.remove(args[0]! as String);
        return <Object?>[null];
      case 'list':
        final accounts = keys.keys.toList()..sort((a, b) => b.compareTo(a)); // the Dart side sorts
        return <Object?>[
          [
            for (final a in accounts) KeyInfoMsg(account: a, last4: secureKeyLast4(keys[a]!.$1), updatedAtMs: keys[a]!.$2),
          ],
        ];
      case 'status':
        return <Object?>[status];
    }
    throw StateError(method);
  }

  void install() {
    const codec = SecureKeysHostApi.pigeonChannelCodec;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    for (final m in _methods) {
      messenger.setMockMessageHandler('$_prefix$m', (message) async {
        final args = codec.decodeMessage(message) as List<Object?>? ?? const <Object?>[];
        return codec.encodeMessage(handle(m, args));
      });
    }
  }
}

void _uninstall() {
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  for (final m in _methods) {
    messenger.setMockMessageHandler('$_prefix$m', null);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeNative native;
  late SecureKeyStore store;

  setUp(() {
    native = _FakeNative()..install();
    store = SecureKeyStore();
  });

  tearDown(_uninstall);

  test('the default constructor is the platform store', () {
    expect(store, isA<PlatformSecureKeyStore>());
  });

  test('set / get / list / delete round trip through the channel', () async {
    await store.set('openai', _bytes('sk-proj-0000000000-ABCD'));
    native.clockMs += 1000;
    await store.set('anthropic', _bytes('sk-ant-1111111111-WXYZ'));

    final read = (await store.get('openai'))!;
    expect(utf8.decode(read), 'sk-proj-0000000000-ABCD');
    read.fillRange(0, read.length, 0); // the returned buffer is writable (the reply buffer is not)
    expect(utf8.decode((await store.get('openai'))!), 'sk-proj-0000000000-ABCD');

    expect(await store.list(), [
      SecureKeyInfo(account: 'anthropic', last4: 'WXYZ', updatedAt: DateTime.fromMillisecondsSinceEpoch(1800000001000, isUtc: true)),
      SecureKeyInfo(account: 'openai', last4: 'ABCD', updatedAt: DateTime.fromMillisecondsSinceEpoch(1800000000000, isUtc: true)),
    ]);
    expect(await store.status(), SecureKeyStoreStatus.ok);

    await store.delete('openai');
    expect(await store.get('openai'), isNull);
    expect(native.keys.keys, ['anthropic']);
  });

  test('useSecret clears the writable copy', () async {
    await store.setText('openai', 'sk-proj-0000000000-ABCD');
    late Uint8List seen;
    await store.useSecret('openai', (s) => seen = s);
    expect(seen.every((b) => b == 0), isTrue);
  });

  test('bad arguments fail before anything is sent', () async {
    await expectLater(store.set('Open AI', _bytes('sk-0000000000')), throwsA(_code(SecureKeyErrorCode.invalidArgument)));
    await expectLater(store.set('openai', Uint8List(0)), throwsA(_code(SecureKeyErrorCode.invalidArgument)));
    await expectLater(store.set('openai', Uint8List(4097)), throwsA(_code(SecureKeyErrorCode.invalidArgument)));
    await expectLater(store.get('a/b'), throwsA(_code(SecureKeyErrorCode.invalidArgument)));
    await expectLater(store.delete(''), throwsA(_code(SecureKeyErrorCode.invalidArgument)));
    expect(native.calls, isEmpty);
  });

  test('native error codes map to SecureKeyErrorCode', () async {
    const expected = {
      'invalidArgument': SecureKeyErrorCode.invalidArgument,
      'locked': SecureKeyErrorCode.locked,
      'keysLost': SecureKeyErrorCode.keysLost,
      'notSupportedOnDevice': SecureKeyErrorCode.notSupportedOnDevice,
      'internal': SecureKeyErrorCode.internal,
      'somethingElse': SecureKeyErrorCode.internal,
    };
    for (final MapEntry(key: native_, value: code) in expected.entries) {
      native.failWith = native_;
      await expectLater(store.get('openai'), throwsA(_code(code)), reason: native_);
      await expectLater(store.list(), throwsA(_code(code)), reason: native_);
    }
    expect(PlatformSecureKeyStore.errorCodeOf('channel-error'), SecureKeyErrorCode.notSupportedOnDevice);
  });

  test('keysLost status from the Android side', () async {
    native.status = SecureKeysStatusMsg.keysLost;
    expect(await store.status(), SecureKeyStoreStatus.keysLost);
  });

  test('no registered plugin is notSupportedOnDevice', () async {
    _uninstall();
    await expectLater(store.get('openai'), throwsA(_code(SecureKeyErrorCode.notSupportedOnDevice)));
    await expectLater(store.status(), throwsA(_code(SecureKeyErrorCode.notSupportedOnDevice)));
  });
}
