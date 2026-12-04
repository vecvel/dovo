// The photo editor's wiring (lib/wiring/photo_wiring.dart): the app root joins the video editor's
// photo intents to Still Photo Mode in dovo_photo, and feeds the photo tray the engine's support.

import 'dart:async';

import 'package:dovo/wiring/photo_wiring.dart';
import 'package:dovo_editor/dovo_editor.dart' show EditorMediaRef, editorCapabilitiesProvider, photoEditorOpenerProvider;
import 'package:dovo_editor_engine_api/dovo_editor_engine_api.dart' show EditorCapabilities;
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
}
