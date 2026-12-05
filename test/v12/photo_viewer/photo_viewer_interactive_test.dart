// Live Photos playback and Live Text / OCR in the fullscreen photo viewer.

// The root package reaches dovo_library(_native) through dovo_features.
// ignore_for_file: depend_on_referenced_packages

import 'dart:async';
import 'dart:ui' show Tristate;

import 'package:dovo_features/src/library/files/library_store_providers.dart';
import 'package:dovo_features/files_home.dart' show openPhotoViewer;
import 'package:dovo_photo/viewer.dart';
import 'package:dovo_library/core.dart';
import 'package:dovo_features/src/library/sources/system_photos_source.dart';
import 'package:dovo_library/native.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../library_test_utils.dart';
import 'photo_viewer_fixtures.dart';

Widget _launcher(List<PhotoGridItem> photos) => Builder(
      builder: (context) => Center(
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          for (var i = 0; i < photos.length; i++)
            GestureDetector(
              key: ValueKey('open-$i'),
              onTap: () => openPhotoViewer(context, photos, i),
              child: SizedBox(width: 60, height: 30, child: Text('open $i')),
            ),
        ]),
      ),
    );

Widget _app(
  LibraryTestEnv env,
  Widget home, {
  LibraryStore? store,
  PhotoViewerHooks hooks = PhotoViewerHooks.none,
  double textScale = 1.0,
}) =>
    libraryTestApp(
      env,
      home,
      platform: TargetPlatform.iOS,
      textScale: textScale,
      overrides: [
        if (store != null) libraryStoreProvider.overrideWithValue(store),
        systemPhotoLibraryProvider.overrideWithValue(null),
        photoViewerHooksProvider.overrideWithValue(hooks),
      ],
    );

PhotoViewerScreenState _viewer(WidgetTester tester) =>
    tester.state<PhotoViewerScreenState>(find.byType(PhotoViewerScreen));

Future<void> _open(WidgetTester tester, int i) async {
  await tester.tap(find.byKey(ValueKey('open-$i')));
  await tester.pumpAndSettle();
}

Future<void> _drain(WidgetTester tester) async {
  await tester.pump(const Duration(seconds: 3));
  await tester.pumpAndSettle();
}

Future<void> _sendNativeViewCallback(String channelName, String method, [Object? arguments]) async {
  const codec = StandardMethodCodec();
  final data = codec.encodeMethodCall(MethodCall(method, arguments));
  await TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .handlePlatformMessage(channelName, data, (_) {});
}

Map<Object?, Object?> _decodeCreationParams(Object? raw) {
  if (raw is Map<Object?, Object?>) return raw;
  if (raw is Uint8List) {
    final decoded = const StandardMessageCodec().decodeMessage(ByteData.sublistView(raw));
    if (decoded is Map<Object?, Object?>) return decoded;
  }
  return const {};
}

void main() {
  const ocrChannel = MethodChannel(NativePhotoOcr.channelName);
  final iosVariant = TargetPlatformVariant.only(TargetPlatform.iOS);

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ocrChannel, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform_views, null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  test('PhotoViewerEntry extracts Apple Photos localIdentifier and flags', () {
    final liveSystem = resolvePhotoViewerEntry(systemPhoto('ASSET-42/L0/001', live: true));
    expect(liveSystem.applePhotosLocalIdentifier, 'ASSET-42/L0/001');
    expect(liveSystem.canPlayLivePhoto, isTrue);
    expect(liveSystem.canRecognizeText, isTrue);

    final stillSystem = resolvePhotoViewerEntry(systemPhoto('ASSET-99/L0/001', live: false));
    expect(stillSystem.canPlayLivePhoto, isFalse);
    expect(stillSystem.canRecognizeText, isTrue);

    final desktop = resolvePhotoViewerEntry(desktopPhoto('/tmp/receipt.jpg'));
    expect(desktop.applePhotosLocalIdentifier, isNull);
    expect(desktop.canPlayLivePhoto, isFalse);
    expect(desktop.canRecognizeText, isTrue);
  });

  testWidgets('tapping LIVE badge or long-pressing plays Live Photo and exits on playback end', variant: iosVariant, (tester) async {
    useSurface(tester, librarySurfaces[2]);
    final createdViews = <(int id, String viewType, Map<Object?, Object?> params)>[];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform_views, (call) async {
      if (call.method == 'create') {
        final args = call.arguments as Map<Object?, Object?>;
        createdViews.add((
          args['id'] as int,
          args['viewType'] as String,
          _decodeCreationParams(args['params']),
        ));
      }
      return null;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ocrChannel, (call) async => false);

    final env = await LibraryTestEnv.create();
    final photos = [
      systemPhoto('LIVE-1/L0/001', live: true),
      systemPhoto('STILL-2/L0/001', live: false),
    ];
    await tester.pumpWidget(_app(env, _launcher(photos)));
    await _open(tester, 0);

    expect(find.byKey(const ValueKey('photo-viewer-live')), findsOneWidget);
    expect(_viewer(tester).playingLivePhoto, isFalse);

    // Tap LIVE badge to start native Live Photo playback.
    await tester.tap(find.byKey(const ValueKey('photo-viewer-live')));
    await tester.pumpAndSettle();
    expect(_viewer(tester).playingLivePhoto, isTrue);
    expect(find.byKey(const ValueKey('photo-viewer-live-overlay')), findsOneWidget);
    expect(createdViews, hasLength(1));
    expect(createdViews.single.$2, NativeLivePhotoView.viewType);
    expect(createdViews.single.$3['localIdentifier'], 'LIVE-1/L0/001');
    expect(createdViews.single.$3['autoPlay'], isTrue);

    // Native playback finishes -> overlay closes automatically.
    final viewId = createdViews.single.$1;
    await _sendNativeViewCallback('${NativeLivePhotoView.viewType}_$viewId', 'onPlaybackEnded');
    await tester.pumpAndSettle();
    expect(_viewer(tester).playingLivePhoto, isFalse);
    expect(find.byKey(const ValueKey('photo-viewer-live-overlay')), findsNothing);

    // Long-press on the Live Photo also starts playback; Escape stops it.
    await tester.longPress(find.byKey(const ValueKey('photo-viewer-pages')));
    await tester.pumpAndSettle();
    expect(_viewer(tester).playingLivePhoto, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(_viewer(tester).playingLivePhoto, isFalse);
    expect(find.byType(PhotoViewerScreen), findsOneWidget);

    await tester.pumpWidget(const SizedBox());
    await env.dispose();
  });

  testWidgets('Live Text button opens native VisionKit overlay, copies all text, and exits cleanly', variant: iosVariant, (tester) async {
    useSurface(tester, librarySurfaces[2]);
    final createdViews = <(int id, String viewType, Map<Object?, Object?> params)>[];
    String? copiedText;

    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform_views, (call) async {
      if (call.method == 'create') {
        final args = call.arguments as Map<Object?, Object?>;
        createdViews.add((
          args['id'] as int,
          args['viewType'] as String,
          _decodeCreationParams(args['params']),
        ));
      }
      return null;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copiedText = (call.arguments as Map<Object?, Object?>?)?['text'] as String?;
      }
      return null;
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ocrChannel, (call) async {
      return switch (call.method) {
        'isLiveTextSupported' => true,
        'recognizeText' => 'Menu OCR Copy',
        _ => null,
      };
    });

    final env = await LibraryTestEnv.create();
    final photos = [systemPhoto('DOC-1/L0/001', live: true)];
    await tester.pumpWidget(_app(env, _launcher(photos)));
    await _open(tester, 0);

    // Live Text scanning icon appears in toolbar only once OCR finds text.
    final liveTextBtn = find.byKey(const ValueKey('photo-viewer-live-text'));
    expect(liveTextBtn, findsOneWidget);
    expect(find.descendant(of: liveTextBtn, matching: find.byIcon(DovoIcons.liveText)), findsOneWidget);

    // Tap Live Text -> mounts bounded NativeLiveTextView below header, locks swipe, hides toolbar.
    await tester.tap(liveTextBtn);
    await tester.pumpAndSettle();
    expect(_viewer(tester).liveTextActive, isTrue);
    expect(_viewer(tester).swipeLocked, isTrue);
    expect(find.byKey(const ValueKey('photo-viewer-live-text-overlay')), findsOneWidget);
    expect(find.byKey(const ValueKey('photo-viewer-toolbar')), findsNothing);
    expect(find.text('Scanning photo…'), findsOneWidget);
    final headerDoneRect = tester.getRect(find.byKey(const ValueKey('photo-viewer-live-text-done')));
    final nativeViewRect = tester.getRect(find.byType(NativeLiveTextView));
    expect(nativeViewRect.top, greaterThanOrEqualTo(headerDoneRect.bottom));
    expect(createdViews, hasLength(1));
    expect(createdViews.single.$2, NativeLiveTextView.viewType);
    expect(createdViews.single.$3['localIdentifier'], 'DOC-1/L0/001');

    // VisionKit finishes analysis with recognized text.
    final viewId = createdViews.single.$1;
    await _sendNativeViewCallback(
      '${NativeLiveTextView.viewType}_$viewId',
      'onAnalysisReady',
      <String, Object?>{'hasText': true, 'transcript': 'Invoice #42\nTotal 99'},
    );
    await tester.pumpAndSettle();
    expect(find.text('Touch and hold text to select'), findsOneWidget);
    final copyAllBtn = find.byKey(const ValueKey('photo-viewer-live-text-copy'));
    expect(copyAllBtn, findsOneWidget);
    expect(find.text('Copy all'), findsNothing);
    expect(find.descendant(of: copyAllBtn, matching: find.byIcon(DovoIcons.copy)), findsOneWidget);

    // Tap Copy icon -> writes transcript to clipboard and shows toast.
    await tester.tap(copyAllBtn);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
    expect(copiedText, 'Invoice #42\nTotal 99');
    expect(find.text('Copied text'), findsOneWidget);
    await _drain(tester);

    // Tap Done -> exits Live Text mode and restores toolbar.
    await tester.tap(find.byKey(const ValueKey('photo-viewer-live-text-done')));
    await tester.pumpAndSettle();
    expect(_viewer(tester).liveTextActive, isFalse);
    expect(_viewer(tester).swipeLocked, isFalse);
    expect(find.byKey(const ValueKey('photo-viewer-toolbar')), findsOneWidget);

    // Selecting and copying text live on the toolbar's text button only (owner 2026-12-03): this
    // photo's ⋯ menu held nothing else, so the button is gone.
    expect(find.byKey(const ValueKey('photo-viewer-more')), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await env.dispose();
  });

  testWidgets('Live Text button keeps its place, disabled, when the photo has no recognized text', variant: iosVariant, (tester) async {
    useSurface(tester, librarySurfaces[2]);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ocrChannel, (call) async {
      return switch (call.method) {
        'isLiveTextSupported' => true,
        'recognizeText' => null,
        _ => null,
      };
    });

    final env = await LibraryTestEnv.create();
    final lib = await ViewerLib.open(tester);
    await lib.addPhoto(tester, 'landscape.jpg', DateTime(2026, 10, 2));
    final photos = dovoItems(lib.store);
    await tester.pumpWidget(_app(env, _launcher(photos), store: lib.store));
    await _open(tester, 0);

    final button = find.byKey(const ValueKey('photo-viewer-live-text'));
    expect(button, findsOneWidget, reason: 'the bar keeps its icons in place');
    expect(tester.widget<DovoIconButton>(button).onPressed, isNull, reason: 'disabled: no text');
    final semantics = tester.getSemantics(find.bySemanticsLabel('Live Text, unavailable'));
    expect(semantics.flagsCollection.isEnabled, Tristate.isFalse);
    await tester.tap(button, warnIfMissed: false);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('photo-viewer-live-text-overlay')), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await lib.close(tester);
    await env.dispose();
  });

  testWidgets('Live Text button is disabled while the photo is probed, then enabled once text is found', variant: iosVariant,
      (tester) async {
    useSurface(tester, librarySurfaces[2]);
    final probe = Completer<String?>();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ocrChannel, (call) async {
      return switch (call.method) {
        'isLiveTextSupported' => true,
        'recognizeText' => probe.future,
        _ => null,
      };
    });

    final env = await LibraryTestEnv.create();
    final lib = await ViewerLib.open(tester);
    await lib.addPhoto(tester, 'receipt.jpg', DateTime(2026, 10, 2));
    final photos = dovoItems(lib.store);
    await tester.pumpWidget(_app(env, _launcher(photos), store: lib.store));
    await _open(tester, 0);

    final button = find.byKey(const ValueKey('photo-viewer-live-text'));
    expect(button, findsOneWidget);
    final probing = tester.getRect(button);
    expect(tester.widget<DovoIconButton>(button).onPressed, isNull, reason: 'still being probed');

    probe.complete('Receipt');
    await tester.pumpAndSettle();
    expect(tester.widget<DovoIconButton>(button).onPressed, isNotNull, reason: 'text found');
    expect(tester.getSemantics(find.bySemanticsLabel('Live Text')).flagsCollection.isEnabled, Tristate.isTrue);
    expect(tester.getRect(button), probing, reason: 'nothing on the bar moves');

    await tester.pumpWidget(const SizedBox());
    await lib.close(tester);
    await env.dispose();
  });

  testWidgets('Live Text button stays hidden where the device has no Live Text', variant: iosVariant, (tester) async {
    useSurface(tester, librarySurfaces[2]);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ocrChannel, (call) async {
      return switch (call.method) {
        'isLiveTextSupported' => false,
        'recognizeText' => 'Receipt',
        _ => null,
      };
    });

    final env = await LibraryTestEnv.create();
    final lib = await ViewerLib.open(tester);
    await lib.addPhoto(tester, 'receipt.jpg', DateTime(2026, 10, 2));
    final photos = dovoItems(lib.store);
    await tester.pumpWidget(_app(env, _launcher(photos), store: lib.store));
    await _open(tester, 0);

    expect(find.byKey(const ValueKey('photo-viewer-live-text')), findsNothing);

    await tester.pumpWidget(const SizedBox());
    await lib.close(tester);
    await env.dispose();
  });

  testWidgets('narrow 280px layout with Live Photo + Live Text + Slideshow + More has no overflow', variant: iosVariant, (tester) async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ocrChannel, (call) async {
      return switch (call.method) {
        'isLiveTextSupported' => true,
        'recognizeText' => 'Receipt',
        _ => null,
      };
    });

    final env = await LibraryTestEnv.create();
    final lib = await ViewerLib.open(tester);
    await lib.addPhoto(tester, 'Very long Live Photo name on tiny screen.heic', DateTime(2026, 10, 2), flags: EntryMeta.flagLive);
    await lib.addPhoto(tester, 'second.jpg', DateTime(2026, 10, 1));
    final photos = dovoItems(lib.store);

    useSurface(tester, const TestSurface(Size(280, 560), 1.35, padding: EdgeInsets.only(top: 20, bottom: 20)));
    await tester.pumpWidget(_app(env, _launcher(photos), store: lib.store, textScale: 1.35));
    await _open(tester, 0);

    expect(find.byKey(const ValueKey('photo-viewer-live')), findsOneWidget);
    expect(find.byKey(const ValueKey('photo-viewer-live-text')), findsOneWidget);
    expect(find.byKey(const ValueKey('photo-viewer-slideshow')), findsOneWidget);
    expect(find.byKey(const ValueKey('photo-viewer-more')), findsOneWidget);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox());
    await lib.close(tester);
    await env.dispose();
  });

  testWidgets('LIVE badge has no yellow underline and play triangle starts slideshow immediately beside LIVE',
      variant: iosVariant, (tester) async {
    useSurface(tester, librarySurfaces[2]);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform_views, (call) async => null);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(ocrChannel, (call) async => true);

    final env = await LibraryTestEnv.create();
    final photos = [
      systemPhoto('LIVE-10/L0/001', live: true),
      systemPhoto('STILL-11/L0/001', live: false),
      systemPhoto('STILL-12/L0/001', live: false),
    ];
    await tester.pumpWidget(_app(env, _launcher(photos)));
    await _open(tester, 0);

    // LIVE badge text must explicitly suppress Flutter's fallback yellow double underline.
    final liveText = tester.widget<Text>(find.descendant(
      of: find.byKey(const ValueKey('photo-viewer-live')),
      matching: find.text('LIVE'),
    ));
    expect(liveText.style?.decoration, TextDecoration.none);
    final defaultStyle = DefaultTextStyle.of(tester.element(find.byKey(const ValueKey('photo-viewer-live')))).style;
    expect(defaultStyle.decoration, TextDecoration.none);

    // LIVE badge and play triangle do not overlap and both have >= 44px hit height.
    final liveRect = tester.getRect(find.byKey(const ValueKey('photo-viewer-live')));
    final playRect = tester.getRect(find.byKey(const ValueKey('photo-viewer-slideshow')));
    expect(liveRect.right, lessThanOrEqualTo(playRect.left));
    expect(liveRect.height, greaterThanOrEqualTo(44));
    expect(playRect.height, greaterThanOrEqualTo(44));

    // Tapping LIVE toggles Live Photo playback on and off cleanly.
    await tester.tap(find.byKey(const ValueKey('photo-viewer-live')));
    await tester.pumpAndSettle();
    expect(_viewer(tester).playingLivePhoto, isTrue);

    // Tapping the play triangle even while Live Photo is active stops Live Photo and starts Slideshow immediately.
    await tester.tap(find.byKey(const ValueKey('photo-viewer-slideshow')));
    await tester.pump();
    expect(_viewer(tester).playingLivePhoto, isFalse);
    expect(_viewer(tester).slideshowPlaying, isTrue);
    expect(find.byKey(const ValueKey('photo-viewer-slideshow-pill')), findsNothing);
    expect(find.byKey(ValueKey('photo-viewer-slide-${photos[0].id.value}')), findsOneWidget);

    // Slideshow advances automatically and stops on tap.
    await tester.pump(photoViewerSlideshowInterval);
    expect(_viewer(tester).index, 1);
    expect(find.byKey(ValueKey('photo-viewer-slide-${photos[1].id.value}')), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('photo-viewer-slideshow-view')));
    await tester.pumpAndSettle();
    expect(_viewer(tester).slideshowPlaying, isFalse);
    expect(_viewer(tester).chromeVisible, isTrue);

    await tester.pumpWidget(const SizedBox());
    await env.dispose();
  });
}
