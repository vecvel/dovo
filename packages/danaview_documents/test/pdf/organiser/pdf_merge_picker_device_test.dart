// The picker sheet's device sources: with nothing in Danaview the empty state says so and offers
// "Choose from Photos" and "Browse Files" (no search); with candidates "From Photos" and "From
// Files" head the sheet; a single picker returns the device pick at once, a multiple one lists and
// checks every pick; without device sources the sheet keeps its library-only copy; and the sheet
// fits 280 / 375 px at text scale 1.35 with 44 px labelled targets.

import 'package:danaview_documents/danaview_documents.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../card/doc_harness.dart';

const _a = PdfMergeItem(path: '/l/a.jpg', displayName: 'A.jpg', isImage: true);
const _new1 = PdfMergeItem(path: '/l/new1.heic', displayName: 'New 1.heic', isImage: true);
const _new2 = PdfMergeItem(path: '/l/new2.jpg', displayName: 'New 2.jpg', isImage: true);

void main() {
  late List<bool> photoCalls;
  late List<bool> fileCalls;
  late List<PdfMergeItem> devicePicks;

  setUp(() {
    photoCalls = [];
    fileCalls = [];
    devicePicks = const [_new1, _new2];
  });

  Future<List<PdfMergeItem>> fromPhotos(BuildContext context, {required bool multiple}) async {
    photoCalls.add(multiple);
    return multiple ? devicePicks : devicePicks.take(1).toList();
  }

  Future<List<PdfMergeItem>> fromFiles(BuildContext context, {required bool multiple}) async {
    fileCalls.add(multiple);
    return multiple ? devicePicks : devicePicks.take(1).toList();
  }

  Future<List<PdfMergeItem>?> Function() open(
    WidgetTester tester, {
    List<PdfMergeItem> candidates = const [],
    bool single = false,
    bool device = true,
    double textScale = 1,
  }) {
    List<PdfMergeItem>? result;
    var done = false;
    return () async {
      await tester.pumpWidget(docApp(
        Builder(
          builder: (context) => DanaviewButton(
            label: 'open',
            onPressed: () async {
              result = await showPdfMergePicker(
                context,
                candidates: candidates,
                title: 'Choose a photo',
                emptyTitle: 'No photos in Danaview yet',
                emptyIcon: DanaviewIcons.photos,
                single: single,
                minPicks: single ? 1 : 2,
                pickFromPhotos: device ? fromPhotos : null,
                pickFromFiles: device ? fromFiles : null,
              );
              done = true;
            },
          ),
        ),
        textScale: textScale,
      ));
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      return done ? result : null;
    };
  }

  testWidgets('nothing in Danaview: the empty state offers Choose from Photos and Browse Files', (tester) async {
    await open(tester, single: true)();
    expect(find.text('No photos in Danaview yet'), findsOneWidget);
    expect(find.text(pdfPickerDeviceEmptyMessage), findsOneWidget);
    expect(find.text('Import some into Danaview first.'), findsNothing);
    expect(find.text('Choose from Photos'), findsOneWidget);
    expect(find.text('Browse Files'), findsOneWidget);
    expect(find.byType(DanaviewSearchField), findsNothing, reason: 'nothing to search');
    expect(find.byKey(const ValueKey('pdf-merge-picker-from-photos')), findsNothing, reason: 'the empty state holds the actions');
  });

  testWidgets('single: Choose from Photos returns the first device pick at once', (tester) async {
    List<PdfMergeItem>? result;
    await tester.pumpWidget(docApp(Builder(
      builder: (context) => DanaviewButton(
        label: 'open',
        onPressed: () async => result = await showPdfMergePicker(context, candidates: const [], single: true, pickFromPhotos: fromPhotos, pickFromFiles: fromFiles),
      ),
    )));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('pdf-merge-picker-empty-photos')));
    await tester.pumpAndSettle();
    expect(photoCalls, [false], reason: 'a single pick');
    expect(result, [_new1]);
    expect(find.byType(PdfMergePickerBody), findsNothing, reason: 'the sheet closed');
  });

  testWidgets('multiple: From Files lists and checks every pick next to the Danaview photos', (tester) async {
    List<PdfMergeItem>? result;
    await tester.pumpWidget(docApp(Builder(
      builder: (context) => DanaviewButton(
        label: 'open',
        onPressed: () async => result = await showPdfMergePicker(
          context,
          candidates: const [_a],
          confirmLabel: 'Merge',
          minPicks: 2,
          pickFromPhotos: fromPhotos,
          pickFromFiles: fromFiles,
        ),
      ),
    )));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    expect(find.text('From Photos'), findsOneWidget);
    expect(find.text('From Files'), findsOneWidget);
    expect(find.byType(DanaviewSearchField), findsOneWidget);
    final photosTop = tester.getTopLeft(find.byKey(const ValueKey('pdf-merge-picker-from-photos'))).dy;
    expect(photosTop, lessThan(tester.getTopLeft(find.byType(DanaviewSearchField)).dy), reason: 'the device row heads the sheet');

    await tester.tap(find.byKey(const ValueKey('pdf-merge-picker-from-files')));
    await tester.pumpAndSettle();
    expect(fileCalls, [true], reason: 'a multiple pick');
    expect(find.text('New 1.heic'), findsOneWidget);
    expect(find.text('New 2.jpg'), findsOneWidget);
    expect(find.text('Merge 2'), findsOneWidget, reason: 'both picks are checked');

    // A repeated pick isn't listed twice.
    await tester.tap(find.byKey(const ValueKey('pdf-merge-picker-from-photos')));
    await tester.pumpAndSettle();
    expect(find.text('New 1.heic'), findsOneWidget);
    expect(find.text('Merge 2'), findsOneWidget);

    await tester.tap(find.text('A.jpg'));
    await tester.pump();
    expect(find.text('Merge 3'), findsOneWidget);
    await tester.ensureVisible(find.byKey(const ValueKey('pdf-merge-picker-add')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('pdf-merge-picker-add')));
    await tester.pumpAndSettle();
    expect(result, [_new1, _new2, _a]);
  });

  testWidgets('a cancelled device pick leaves the sheet as it was', (tester) async {
    devicePicks = const [];
    final run = open(tester, candidates: const [_a]);
    await run();
    await tester.tap(find.byKey(const ValueKey('pdf-merge-picker-from-photos')));
    await tester.pumpAndSettle();
    expect(photoCalls, [true]);
    expect(find.byType(PdfMergePickerBody), findsOneWidget);
    expect(find.text('Merge 2'), findsNothing);
  });

  testWidgets('a search without a match says so, not the empty state', (tester) async {
    await open(tester, candidates: const [_a])();
    await tester.enterText(find.byType(EditableText), 'zzz');
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('No matches'), findsOneWidget);
    expect(find.text('No photos in Danaview yet'), findsNothing);
  });

  testWidgets('without device sources the sheet stays library-only', (tester) async {
    await open(tester, device: false)();
    expect(find.text(pdfPickerLibraryEmptyMessage), findsOneWidget);
    expect(find.text('Choose from Photos'), findsNothing);
    expect(find.text('Browse Files'), findsNothing);
  });

  group('surface matrix', () {
    for (final size in const [Size(280, 560), Size(375, 812)]) {
      for (final empty in [true, false]) {
        final surface = DocSurface(size, 1.35);
        testWidgets('no overflow and 44 px labelled targets at $surface (${empty ? 'empty' : 'with photos'})', (tester) async {
          applyDocSurface(tester, surface);
          final handle = tester.ensureSemantics();
          await open(tester, candidates: empty ? const [] : const [_a], textScale: 1.35)();
          expectNoLayoutErrors(tester, surface);
          await expectTargetsAndLabels(tester);
          handle.dispose();
        });
      }
    }
  });
}
