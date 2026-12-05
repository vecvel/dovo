// The photo editor's wiring (lib/wiring/photo_wiring.dart): the app root joins the video editor's
// photo intents to Still Photo Mode in dovo_photo, and feeds the photo tray the engine's support.

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dovo/wiring/photo_wiring.dart';
import 'package:dovo_video/editor.dart' show EditorMediaRef, editorCapabilitiesProvider, photoEditorOpenerProvider;
import 'package:dovo_render/dovo_render.dart' show EditorCapabilities;
import 'package:dovo_photo/editor.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _photo = EditorMediaRef(pathOrUri: 'content://media/photo/1', displayName: 'IMG_4210.HEIC', libraryId: 'fe_1', width: 4032, height: 3024);
const _photo2 = EditorMediaRef(pathOrUri: 'content://media/photo/2', displayName: 'IMG_4211.HEIC');

void main() {
  test('an intent item maps to a Still Photo Mode item field by field', () {
    expect(
      photoEditorItemOf(_photo),
      const PhotoEditorItem(pathOrUri: 'content://media/photo/1', displayName: 'IMG_4210.HEIC', libraryId: 'fe_1', width: 4032, height: 3024),
    );
  });

  test("the tray follows the engine's support; unknown while the capabilities load", () async {
    final supported = Completer<EditorCapabilities>();
    final container = ProviderContainer(overrides: [
      ...photoEditorOverrides(),
      editorCapabilitiesProvider.overrideWith((ref) => supported.future),
    ]);
    addTearDown(container.dispose);
    final sub = container.listen(photoEngineSupportedProvider, (_, __) {});
    expect(sub.read(), isNull);
    supported.complete(const EditorCapabilities(supported: false));
    await container.read(editorCapabilitiesProvider.future);
    expect(sub.read(), isFalse);
  });

  testWidgets("the launcher's opener pushes Still Photo Mode and completes when Back pops it", (tester) async {
    late BuildContext context;
    late ProviderContainer container;
    await tester.pumpWidget(ProviderScope(
      overrides: [
        ...photoEditorOverrides(),
        editorCapabilitiesProvider.overrideWith((ref) async => const EditorCapabilities(supported: true)),
      ],
      child: MaterialApp(
        theme: DovoTheme.darkTheme,
        home: Consumer(builder: (ctx, ref, _) {
          context = ctx;
          container = ProviderScope.containerOf(ctx, listen: false);
          return const SizedBox.expand();
        }),
      ),
    ));
    var closed = false;
    unawaited(container.read(photoEditorOpenerProvider)!(context, const [_photo, _photo2]).then((_) => closed = true));
    await tester.pumpAndSettle();
    expect(find.byType(PhotoEditorScreen), findsOneWidget);
    expect(find.text('IMG_4210.HEIC'), findsOneWidget);
    expect(find.text('4032 × 3024'), findsOneWidget);
    expect(find.text('1 of 2'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('photo.back')));
    await tester.pumpAndSettle();
    expect(find.byType(PhotoEditorScreen), findsNothing);
    expect(closed, isTrue);
  });

  test('the colours picked last survive a restart: newest first, once each, at most 8', () async {
    final dir = await Directory.systemTemp.createTemp('recent_colours');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/recent_colours.json');

    final first = DovoRecentColors();
    await keepRecentColours(first, file);
    expect(first.value, isEmpty, reason: 'no file yet');
    for (var i = 1; i <= 10; i++) {
      first.add(Color(0xFF000000 | i));
    }
    first.add(const Color(0xFF000005));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    final saved = [10, 9, 8, 7, 6, 4, 3, 2].map((i) => 0xFF000000 | i).toList();
    expect(jsonDecode(await file.readAsString()), [0xFF000005, ...saved.take(7)]);

    // The next run: the file comes back into a fresh store.
    final next = DovoRecentColors();
    await keepRecentColours(next, file);
    expect([for (final c in next.value) c.toARGB32()], [0xFF000005, ...saved.take(7)]);

    // A broken file starts empty and is written over on the next pick.
    await file.writeAsString('not json');
    final broken = DovoRecentColors();
    await keepRecentColours(broken, file);
    expect(broken.value, isEmpty);
    broken.add(const Color(0xFF123456));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(jsonDecode(await file.readAsString()), [0xFF123456]);
  });
}
