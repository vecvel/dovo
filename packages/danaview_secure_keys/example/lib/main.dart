// OWNER: AIS-11
//
// Example host of danaview_secure_keys: one button runs a save / read / list / delete round trip of
// a throwaway key through the plugin and shows the outcome. No key text is ever shown or logged.

import 'dart:typed_data';

import 'package:danaview_secure_keys/danaview_secure_keys.dart';
import 'package:flutter/widgets.dart';

/// The account the example writes; never a real provider id.
const exampleAccount = 'example.roundtrip';

void main() => runApp(const SecureKeysExampleApp());

/// Saves, reads, lists and deletes [exampleAccount] in [store] and describes the outcome.
Future<String> runRoundTrip(SecureKeyStore store) async {
  final secret = Uint8List.fromList('sk-example-0123456789-WXYZ'.codeUnits);
  try {
    await store.set(exampleAccount, secret);
    final read = await store.get(exampleAccount);
    final same = read != null && read.length == secret.length && Iterable<int>.generate(read.length).every((i) => read[i] == secret[i]);
    read?.fillRange(0, read.length, 0);
    final listed = (await store.list()).where((k) => k.account == exampleAccount).toList();
    await store.delete(exampleAccount);
    final gone = await store.get(exampleAccount) == null;
    final ok = same && listed.length == 1 && listed.single.last4 == 'WXYZ' && gone;
    return ok ? 'round trip ok' : 'round trip failed';
  } on SecureKeyStoreException catch (e) {
    return 'round trip failed: ${e.code.name}';
  } finally {
    secret.fillRange(0, secret.length, 0);
  }
}

/// The example app.
class SecureKeysExampleApp extends StatefulWidget {
  /// The example app over [store] (the platform store when null).
  const SecureKeysExampleApp({super.key, this.store});

  /// The store under test.
  final SecureKeyStore? store;

  @override
  State<SecureKeysExampleApp> createState() => _SecureKeysExampleAppState();
}

class _SecureKeysExampleAppState extends State<SecureKeysExampleApp> {
  late final SecureKeyStore _store = widget.store ?? SecureKeyStore();
  String _outcome = 'not run';
  bool _busy = false;

  Future<void> _run() async {
    setState(() => _busy = true);
    final outcome = await runRoundTrip(_store);
    if (!mounted) return;
    setState(() {
      _busy = false;
      _outcome = outcome;
    });
  }

  @override
  Widget build(BuildContext context) {
    const text = TextStyle(color: Color(0xFFFFFFFF), fontSize: 18);
    return WidgetsApp(
      color: const Color(0xFF000000),
      builder: (context, _) => ColoredBox(
        color: const Color(0xFF000000),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Semantics(
                button: true,
                label: 'Run round trip',
                child: GestureDetector(
                  key: const Key('run'),
                  onTap: _busy ? null : _run,
                  child: Container(
                    constraints: const BoxConstraints(minHeight: 44, minWidth: 44),
                    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 12),
                    color: const Color(0xFFB20710),
                    child: const Text('Run round trip', style: text, textDirection: TextDirection.ltr),
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Text(_outcome, key: const Key('outcome'), style: text, textDirection: TextDirection.ltr),
            ],
          ),
        ),
      ),
    );
  }
}
