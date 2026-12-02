import 'package:dovo_library_native/dovo_library_native.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, debugDefaultTargetPlatformOverride;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel(NativePhotoOcr.channelName);

  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('returns false/null on non-iOS platforms without invoking channel', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
    var called = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      called = true;
      return true;
    });

    const ocr = NativePhotoOcr();
    expect(await ocr.isLiveTextSupported(), isFalse);
    expect(await ocr.recognizeText(filePath: '/tmp/a.jpg'), isNull);
    expect(called, isFalse);
  });

  test('forwards isLiveTextSupported and recognizeText on iOS', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    final calls = <MethodCall>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return switch (call.method) {
        'isLiveTextSupported' => true,
        'recognizeText' => 'Line 1\nLine 2',
        _ => null,
      };
    });

    const ocr = NativePhotoOcr();
    expect(await ocr.isLiveTextSupported(), isTrue);
    final text = await ocr.recognizeText(
      localIdentifier: 'ASSET-123/L0/001',
      quarterTurns: 1,
    );
    expect(text, 'Line 1\nLine 2');
    expect(calls, hasLength(2));
    expect(calls[1].method, 'recognizeText');
    expect(calls[1].arguments, <String, Object?>{
      'localIdentifier': 'ASSET-123/L0/001',
      'quarterTurns': 1,
    });
  });

  test('treats blank OCR responses as null', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async => '   \n\t  ');

    const ocr = NativePhotoOcr();
    expect(await ocr.recognizeText(filePath: '/tmp/blank.jpg'), isNull);
  });
}
