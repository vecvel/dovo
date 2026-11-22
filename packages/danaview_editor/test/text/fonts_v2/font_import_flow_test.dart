// OWNER: AIS-25
//
// The font import flow (AI_STUDIO_PLAN U16, D-61): pick → inspect → rights reminder (with the
// stronger line for restricted fonts) → library → `ui.loadFontFromList` (the registrar) → done
// toast; every refusal shows its U16 line (wrong type, collection and web fonts, too large,
// truncated and other inspector errors, a failed load), a cancel leaves nothing behind, a duplicate
// says so, `content://` picks are materialized, and temporary copies are deleted. Also: the copy of
// every inspector error, and the 280 px @1.35 reminder.

import 'dart:typed_data';

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/app/strings/fonts_strings.dart';
import 'package:danaview_editor/src/editor/text/font_import_flow.dart';
import 'package:danaview_editor/src/editor/text/font_library_controller.dart';
import 'package:danaview_editor_core/formats.dart' show SfntError, SfntErrorCode, maxFontFileBytes;
import 'package:danaview_editor_core/store.dart';
import 'package:danaview_editor_engine_api/danaview_editor_engine_api.dart' show MediaPickKind, MediaPickSource;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../support/support.dart';
import 'fonts_v2_support.dart';

/// A host with one button that runs [runFontImport]; [result] receives its value.
class _Host extends ConsumerWidget {
  const _Host(this.result);

  final List<LibraryFont?> result;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Center(
        child: DanaviewButton.primary(
          key: const ValueKey<String>('run'),
          label: 'Run',
          onPressed: () async => result.add(await runFontImport(context, ref)),
        ),
      );
}

final class ImportRun {
  ImportRun(this.world, this.result, this.container);

  final FontWorld world;
  final List<LibraryFont?> result;
  final ProviderContainer container;
}

Future<ImportRun> pumpHost(WidgetTester tester, FontWorld world, {EditorSurface surface = SurfaceMatrix.phone}) async {
  final result = <LibraryFont?>[];
  final harness = EditorTestHarness(overrides: world.overrides);
  await harness.pumpApp(
    tester,
    DefaultTextStyle(style: DanaviewTextStyles.body.copyWith(fontFamily: DanaviewFonts.family), child: _Host(result)),
    surface: surface,
  );
  await settleLibrary(tester);
  return ImportRun(world, result, harness.containerOf(tester));
}

Future<void> run(WidgetTester tester) async {
  await tester.tap(find.byKey(const ValueKey<String>('run')));
  await settleLibrary(tester);
}

Future<void> finish(WidgetTester tester) async {
  await settleLibrary(tester);
  await tester.pump(const Duration(seconds: 3)); // the toast leaves
  await tester.pump(const Duration(milliseconds: 400));
}

Finder toast(String message) => find.text(message);

void main() {
  setUp(enableFontsV2);

  group('copy', () {
    test('every inspector error maps to one of the U16 lines', () {
      const lines = {FontsStrings.errorUnsupported, FontsStrings.errorTooLarge, FontsStrings.errorLoad};
      for (final code in SfntErrorCode.values) {
        expect(lines, contains(FontsStrings.inspectorError(code)), reason: code.name);
        expect(FontsStrings.importError(FontImportFailure.invalidFont, SfntError(code)), FontsStrings.inspectorError(code));
      }
      expect(FontsStrings.inspectorError(SfntErrorCode.fontCollection), FontsStrings.errorUnsupported);
      expect(FontsStrings.inspectorError(SfntErrorCode.woff2), FontsStrings.errorUnsupported);
      expect(FontsStrings.inspectorError(SfntErrorCode.tooLarge), FontsStrings.errorTooLarge);
      expect(FontsStrings.inspectorError(SfntErrorCode.badChecksum), FontsStrings.errorLoad);
      expect(FontsStrings.importError(FontImportFailure.unsupportedType), FontsStrings.errorUnsupported);
      expect(FontsStrings.importError(FontImportFailure.tooLarge), FontsStrings.errorTooLarge);
      expect(FontsStrings.importError(FontImportFailure.loadFailed), FontsStrings.errorLoad);
      expect(FontsStrings.importError(FontImportFailure.libraryFull), FontsStrings.errorLibraryFull);
    });

    test('the U16 and D-61 wording', () {
      expect(FontsStrings.errorUnsupported, "This file isn't a font Danaview can use (.ttf or .otf).");
      expect(FontsStrings.errorTooLarge, 'Font files up to 30 MB are supported.');
      expect(FontsStrings.errorLoad, "This font couldn't be loaded.");
      expect(FontsStrings.reminder,
          "Only import fonts you have the right to use in videos you make and share. Some font licences don't allow this.");
      expect(FontsStrings.reminderRestricted,
          "This font's licence restricts embedding. Check its licence before you publish videos that use it.");
      expect(FontsStrings.deleteMessage(2), 'Used in 2 projects. Captions using it will show in the app’s default font.');
      expect(FontsStrings.missingBanner(1), '1 font used in this project is missing');
    });
  });

  testWidgets('import: pick, reminder, Import, library, loaded, done toast; the pick copy is deleted', (tester) async {
    final w = FontWorld();
    final r = await pumpHost(tester, w);
    final pick = w.nextPick('Bebas Neue.ttf', fontFixture('BebasNeue-Regular.ttf'));
    await run(tester);
    expect(w.picker.requests.single.kinds, {MediaPickKind.font});
    expect(w.picker.requests.single.source, MediaPickSource.files);
    expect(find.byKey(fontReminderKey), findsOneWidget);
    expect(find.text(FontsStrings.reminder), findsOneWidget);
    expect(find.byKey(fontReminderRestrictedKey), findsNothing);
    expectNoOverflow(tester);
    expectOwnerUiRules(tester);
    await tester.tap(find.byKey(fontReminderImportKey));
    await settleLibrary(tester);
    final fonts = r.container.read(fontLibraryControllerProvider).fonts;
    expect(fonts, hasLength(1));
    final font = fonts.single;
    expect(font.info.family, 'Bebas Neue');
    expect(registered(w.registrar, font.id), isTrue, reason: 'ui.loadFontFromList before it is accepted');
    expect(loadStateIn(r.container, font.id).name, 'loaded');
    expect(toast(FontsStrings.imported(font.displayName)), findsOneWidget);
    expect(w.fs.peek(pick.uri), isNull, reason: 'the temporary pick copy is deleted');
    await finish(tester);
    expect(r.result, [font]);
  });

  testWidgets('a restricted font adds the stronger line; Cancel imports nothing', (tester) async {
    final w = FontWorld();
    final r = await pumpHost(tester, w);
    w.nextPick('restricted.ttf', fontFixture('restricted.ttf'));
    await run(tester);
    expect(find.byKey(fontReminderRestrictedKey), findsOneWidget);
    expect(find.text(FontsStrings.reminderRestricted), findsOneWidget);
    await tester.tap(find.byKey(fontReminderCancelKey));
    await settleLibrary(tester);
    expect(r.container.read(fontLibraryControllerProvider).fonts, isEmpty);
    expect(w.registrar.families, isEmpty);
    await finish(tester);
    expect(r.result, [null]);
  });

  testWidgets('a cancelled picker does nothing', (tester) async {
    final w = FontWorld();
    final r = await pumpHost(tester, w);
    await run(tester);
    expect(find.byKey(fontReminderKey), findsNothing);
    expect(r.result, [null]);
  });

  final ttf = fontFixture('minimal.ttf');
  final cases = <(String, String, List<int>, int?, String)>[
    ('a .woff name', 'font.woff', ttf, null, FontsStrings.errorUnsupported),
    ('a collection named .ttf', 'family.ttf', [...'ttcf'.codeUnits, ...List<int>.filled(60, 0)], null, FontsStrings.errorUnsupported),
    ('a WOFF2 named .otf', 'web.otf', [...'wOF2'.codeUnits, ...List<int>.filled(60, 0)], null, FontsStrings.errorUnsupported),
    ('not a font', 'notes.ttf', 'hello, this is text'.codeUnits, null, FontsStrings.errorUnsupported),
    ('a truncated font', 'cut.ttf', ttf.sublist(0, 40), null, FontsStrings.errorLoad),
    ('a bad checksum', 'bad.ttf', _flipLastByte(ttf), null, FontsStrings.errorLoad),
    ('too large (reported size)', 'huge.ttf', ttf, maxFontFileBytes + 1, FontsStrings.errorTooLarge),
  ];
  for (final (what, name, bytes, size, message) in cases) {
    testWidgets('refused: $what -> its U16 line, nothing imported', (tester) async {
      final w = FontWorld();
      final r = await pumpHost(tester, w);
      w.nextPick(name, bytes, sizeHint: size);
      await run(tester);
      expect(find.byKey(fontReminderKey), findsNothing);
      expect(toast(message), findsOneWidget);
      expect(r.container.read(fontLibraryControllerProvider).fonts, isEmpty);
      expectNoOverflow(tester);
      await finish(tester);
    });
  }

  testWidgets('refused: the load check fails -> "couldn\'t be loaded"', (tester) async {
    final w = FontWorld()..registrar.fail = true;
    final r = await pumpHost(tester, w);
    w.nextPick('minimal.ttf', ttf);
    await run(tester);
    await tester.tap(find.byKey(fontReminderImportKey));
    await settleLibrary(tester);
    expect(toast(FontsStrings.errorLoad), findsOneWidget);
    expect(r.container.read(fontLibraryControllerProvider).fonts, isEmpty);
    await finish(tester);
  });

  testWidgets('a font already in the library: no reminder, "already in your fonts"', (tester) async {
    final w = FontWorld();
    late LibraryFont seeded;
    seeded = await w.seed('minimal.ttf', displayName: 'Mini');
    final r = await pumpHost(tester, w);
    w.nextPick('copy of minimal.ttf', ttf);
    await run(tester);
    expect(find.byKey(fontReminderKey), findsNothing);
    expect(toast(FontsStrings.alreadyImported('Mini')), findsOneWidget);
    expect(registered(w.registrar, seeded.id), isTrue);
    expect(r.container.read(fontLibraryControllerProvider).fonts, [seeded]);
    await finish(tester);
  });

  testWidgets('a content:// pick is copied into work/picks first, and the copy is deleted', (tester) async {
    final w = FontWorld();
    final r = await pumpHost(tester, w);
    w.nextPick('Mini.otf', fontFixture('minimal-bold-italic.otf'), contentUri: true);
    await run(tester);
    expect(w.materialized, hasLength(1));
    await tester.tap(find.byKey(fontReminderImportKey));
    await settleLibrary(tester);
    expect(r.container.read(fontLibraryControllerProvider).fonts.single.info.fileExtension, 'otf');
    expect(w.fs.filePaths.where((f) => f.contains('materialized')), isEmpty);
    await finish(tester);
  });

  testSurfaces('the reminder fits (restricted line included)', (tester, surface) async {
    final w = FontWorld();
    await pumpHost(tester, w, surface: surface);
    w.nextPick('restricted.ttf', fontFixture('restricted.ttf'));
    await run(tester);
    expect(find.byKey(fontReminderRestrictedKey), findsOneWidget);
    expectNoOverflow(tester);
    expectOwnerUiRules(tester);
    expectInside(tester, find.byKey(fontReminderImportKey));
    expect(tester.getSize(find.byKey(fontReminderImportKey)).height, greaterThanOrEqualTo(44));
    await tester.tap(find.byKey(fontReminderCancelKey));
    await finish(tester);
  }, surfaces: const [EditorSurface(Size(280, 500), textScale: 1.35), EditorSurface(Size(1280, 800), textScale: 0.85)]);
}

Uint8List _flipLastByte(Uint8List b) {
  final out = Uint8List.fromList(b);
  out[out.length - 1] ^= 0x5A;
  return out;
}
