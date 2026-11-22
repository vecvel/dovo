import 'package:danaview_library_native/danaview_library_native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel(NativeMediaInfo.channelName);
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('forwards the path and returns the native map', () async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return call.method == 'readImage' ? {'width': 10, 'uti': 'public.heic'} : {'pageCount': 3};
    });
    const reader = NativeMediaInfo();
    expect(await reader.readImage('/a/b.heic'), {'width': 10, 'uti': 'public.heic'});
    expect(await reader.readPdf('/a/c.pdf'), {'pageCount': 3});
    expect(calls.map((c) => (c.method, (c.arguments as Map)['path'])), [('readImage', '/a/b.heic'), ('readPdf', '/a/c.pdf')]);
  });

  test('answers null without a native reader or when the file is unreadable', () async {
    const reader = NativeMediaInfo();
    expect(await reader.readImage('/a/b.heic'), isNull, reason: 'no handler: MissingPluginException');
    messenger.setMockMethodCallHandler(channel, (call) async => throw PlatformException(code: 'unreadable'));
    expect(await reader.readPdf('/a/c.pdf'), isNull);
  });
}
