// OWNER: S4-FIX
//
// FIX-S4Q-1: the PDF viewer's top bar with every S4 tool reported and a PDF with a table of
// contents (Search, Pages, Contents, View options and the app's file menu, 44 pt each) fits every
// width from 280 to 1280 pt at text scale 0.85 to 1.35: no overflow; View options and the host's
// action always on screen; the name keeps a readable width; the bar shows the actions in order
// while they fit and View options lists the rest, so every action is reachable exactly once; an
// action moved into the menu still works; and the annotate and sign modes' bars (without the
// host's file actions) fit the same range.
//
// Owner 2026-12-06: the tools (Organise pages, Annotate, Sign, Merge, Compress) are in the PDF
// tools sheet, opened from View options; none is in the bar or the menu itself.

import 'package:dovo_documents/viewers.dart';
import 'package:dovo_library/core.dart';
import 'package:dovo_documents/pdf.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../card/doc_harness.dart';
import '../../signatures/signature_fakes.dart';
import '../annotate/annotate_fakes.dart';
import '../organiser/organiser_fakes.dart';
import 'pdf_fakes.dart';
import '../../tooltip_finder.dart';

const _name = 'Signed lease agreement for the flat in the old town with every annex and schedule.pdf';
final _file = ViewerFile(
  path: '/library/files/fe_lease/lease.pdf',
  displayName: _name,
  kind: FileKind.document,
  docKind: DocumentKind.pdf,
  id: EntryId.parse('fe_lease'),
);

const _caps = PdfCapabilities(
  platformView: true,
  search: true,
  selection: true,
  outline: true,
  passwords: true,
  textExtraction: true,
  tools: {
    PdfTool.merge, PdfTool.split, PdfTool.reorder, PdfTool.rotate, PdfTool.deletePages, //
    PdfTool.annotate, PdfTool.sign, PdfTool.compress,
  },
);

/// The bar's actions in order: the tooltip in the bar and the label in View options.
const _actions = ['Search in PDF', 'Pages', 'Contents'];

/// The PDF tools sheet's rows in order: (key suffix, title).
const _tools = [('organise', 'Organise pages'), ('annotate', 'Annotate'), ('sign', 'Sign'), ('merge', 'Merge'), ('compress', 'Compress')];

/// The surfaces: every phone width from 280 pt to the iPhone Pro Max, tablets and desktop.
const _widths = [280.0, 320.0, 360.0, 375.0, 390.0, 402.0, 414.0, 440.0, 568.0, 768.0, 1024.0, 1280.0];
const _scales = [0.85, 1.0, 1.35];

void main() {
  late FakePdfDocuments docs;

  setUp(() => docs = FakePdfDocuments(pages: 6, caps: _caps));

  Widget viewer() {
    FakePdfViewController? current;
    return PdfToolsScope(
      environment: PdfToolsEnvironment(
        documents: docs,
        tools: FakePdfPageTools(),
        sink: FakePdfResultSink(),
        pickMergeInputs: (context, current) async => const [],
        annotate: FakePdfAnnotateEngine(),
        signatures: MemorySignatureStore(count: 1),
      ),
      // The app's single-file menu, as `documents_wiring` adds it for a library file.
      child: DocumentHostActions(
        actions: [
          DovoIconButton(
            key: const ValueKey('host-file-menu'),
            icon: DovoIcons.more,
            size: 44,
            onPressed: () {},
            semanticLabel: 'File actions',
            tooltip: 'File actions',
          ),
        ],
        child: PdfViewer(
          file: _file,
          documents: docs,
          onClose: () {},
          onCompress: (context, file, {password}) async {},
          viewBuilder: (context, d, onCreated) => FakeNativeView(controller: current ??= FakePdfViewController(d.pageCount), onCreated: onCreated),
        ),
      ),
    );
  }

  Future<void> open(WidgetTester tester, DocSurface surface) async {
    applyDocSurface(tester, surface);
    await tester.pumpWidget(docApp(viewer(), textScale: surface.textScale));
    await tester.pumpAndSettle();
  }

  void expectOnScreen(WidgetTester tester, Finder f, Size screen, String what) {
    expect(f.hitTestable(), findsOneWidget, reason: what);
    final r = tester.getRect(f);
    expect(r.left >= 0 && r.right <= screen.width + 0.5, isTrue, reason: '$what at $r');
  }

  Future<void> openMenu(WidgetTester tester) async {
    await tester.tap(find.tooltip('View options'));
    await tester.pumpAndSettle();
  }

  Future<void> openTools(WidgetTester tester) async {
    await openMenu(tester);
    await tester.tap(find.text('PDF tools'));
    await tester.pumpAndSettle();
  }

  Future<void> runTool(WidgetTester tester, String id) async {
    await openTools(tester);
    await tester.tap(find.byKey(ValueKey('pdf-viewer-$id')));
    await tester.pumpAndSettle();
  }

  group('FIX-S4Q-1: the top bar fits 280–1280 pt × text scale 0.85–1.35', () {
    for (final width in _widths) {
      for (final scale in _scales) {
        final surface = DocSurface(Size(width, width > 1000 ? 800 : (width > 700 ? 1024 : 812)), scale);
        testWidgets('$surface', (tester) async {
          await open(tester, surface);
          expectNoLayoutErrors(tester, '$surface bar');
          expect(find.byType(PdfViewer), findsOneWidget);
          expect(find.textContaining('Page 1 of'), findsOneWidget, reason: 'the document is open');

          expectOnScreen(tester, find.tooltip('View options'), surface.size, 'View options');
          expectOnScreen(tester, find.byKey(const ValueKey('host-file-menu')), surface.size, 'the app’s file menu');
          expect(tester.getSize(find.text(_name)).width, greaterThanOrEqualTo(63.5), reason: 'the name stays readable');

          // The bar shows a prefix of the actions, in order and on screen.
          final inBar = [for (final tip in _actions) find.tooltip(tip).evaluate().isNotEmpty];
          final shown = inBar.takeWhile((b) => b).length;
          expect(inBar.skip(shown).every((b) => !b), isTrue, reason: 'the bar keeps the order: $inBar');
          for (final tip in _actions.take(shown)) {
            expectOnScreen(tester, find.tooltip(tip), surface.size, tip);
          }
          if (width >= 768) expect(shown, _actions.length, reason: 'everything fits on a tablet or desktop');
          if (width >= 375) expect(shown, greaterThanOrEqualTo(3), reason: 'Search, Pages and Contents stay in the bar on a phone');
          await expectTargetsAndLabels(tester);

          // View options lists the rest, each once, above its own entries.
          await openMenu(tester);
          expectNoLayoutErrors(tester, '$surface menu');
          for (final (i, label) in _actions.indexed) {
            expect(find.text(label), i < shown ? findsNothing : findsOneWidget, reason: '"$label" in the menu with $shown in the bar');
          }
          for (final label in ['PDF tools', 'Fit width']) {
            expect(find.text(label), findsOneWidget, reason: label);
          }
          for (final (_, title) in _tools) {
            expect(find.text(title), findsNothing, reason: '"$title" is in the sheet, not the menu');
          }
          await expectTargetsAndLabels(tester);

          // The sheet lists every tool once, in order.
          await tester.tap(find.text('PDF tools'));
          await tester.pumpAndSettle();
          expectNoLayoutErrors(tester, '$surface tools');
          double? last;
          for (final (id, title) in _tools) {
            final row = find.byKey(ValueKey('pdf-viewer-$id'));
            expect(row, findsOneWidget, reason: title);
            expect(find.descendant(of: row, matching: find.text(title)), findsOneWidget, reason: title);
            final top = tester.getTopLeft(row).dy;
            expect(last == null || top > last, isTrue, reason: '$title comes after the row before it');
            last = top;
          }
          await expectTargetsAndLabels(tester);
        });
      }
    }
  });

  testWidgets('at 280 pt the moved actions and the tools work from View options', (tester) async {
    await open(tester, const DocSurface(Size(280, 560), 1.35));
    expect(find.tooltip('Search in PDF'), findsOneWidget);
    for (final (id, _) in _tools) {
      expect(find.byKey(ValueKey('pdf-viewer-$id')), findsNothing, reason: 'no tool in the bar');
    }

    // Contents opens the outline panel and is shown as selected in the menu.
    await openMenu(tester);
    await tester.tap(find.text('Contents'));
    await tester.pumpAndSettle();
    expect(find.text('Introduction'), findsOneWidget, reason: 'the outline panel');
    expectNoLayoutErrors(tester, 'contents');

    // Annotate starts annotate mode.
    await runTool(tester, 'annotate');
    expect(find.byKey(const ValueKey('pdf-annotate-toolbar')), findsOneWidget);
    expectNoLayoutErrors(tester, 'annotate');
    await tester.tap(find.tooltip('Back'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('pdf-annotate-toolbar')), findsNothing);

    // Sign starts sign mode.
    await runTool(tester, 'sign');
    expect(find.byKey(const ValueKey('pdf-sign-toolbar')), findsOneWidget);
    expectNoLayoutErrors(tester, 'sign');
    await tester.tap(find.tooltip('Back'));
    await tester.pumpAndSettle();

    // Organise pages opens the organiser.
    await runTool(tester, 'organise');
    expect(find.byKey(const ValueKey('pdf-organiser-page-0')), findsOneWidget);
    expectNoLayoutErrors(tester, 'organiser');
  });

  // Annotate and sign mode swap the bar (Back, Undo, Redo, Save) and leave out the host's file
  // actions. Each mode is its own test: a Row reports an overflow only once.
  group('FIX-S4Q-1: the annotate and sign bars fit 280–1280 pt × text scale 0.85–1.35', () {
    for (final (mode, toolbar) in const [
      ('annotate', 'pdf-annotate-toolbar'),
      ('sign', 'pdf-sign-toolbar'),
    ]) {
      for (final width in const [280.0, 320.0, 375.0, 402.0, 768.0, 1280.0]) {
        for (final scale in _scales) {
          final surface = DocSurface(Size(width, width > 1000 ? 800 : (width > 700 ? 1024 : 812)), scale);
          testWidgets('$mode at $surface', (tester) async {
            await open(tester, surface);
            await runTool(tester, mode);
            expect(find.byKey(ValueKey(toolbar)), findsOneWidget);
            expectNoLayoutErrors(tester, '$mode $surface');
            expect(find.byKey(const ValueKey('host-file-menu')), findsNothing, reason: 'no file actions while editing');
            expectOnScreen(tester, find.byKey(ValueKey('pdf-$mode-save')), surface.size, 'Save');
            await expectTargetsAndLabels(tester);
            await tester.tap(find.tooltip('Back'));
            await tester.pumpAndSettle();
            expect(find.byKey(const ValueKey('host-file-menu')), findsOneWidget, reason: 'the file actions are back');
          });
        }
      }
    }
  });

  testWidgets('a wide window keeps every action in the bar; the tools stay in the sheet', (tester) async {
    await open(tester, const DocSurface(Size(1280, 800), 1.0));
    for (final tip in _actions) {
      expect(find.tooltip(tip), findsOneWidget, reason: tip);
    }
    for (final (id, _) in _tools) {
      expect(find.byKey(ValueKey('pdf-viewer-$id')), findsNothing, reason: 'no tool in the bar');
    }
    await openMenu(tester);
    for (final label in _actions) {
      expect(find.text(label), findsNothing, reason: '"$label" is in the bar');
    }
    expect(find.text('PDF tools'), findsOneWidget);
  });
}
