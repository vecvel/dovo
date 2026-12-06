// The PDF viewer's tools sheet in tests: View options › PDF tools lists Organise pages, Annotate,
// Sign, Merge and Compress as rows keyed `pdf-viewer-<id>` (owner 2026-12-06).

import 'package:dovo_documents/viewers.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _settle(WidgetTester tester) => tester.pumpAndSettle();

/// Opens the sheet. False, with the menu closed again, when the viewer offers no tool.
Future<bool> openPdfTools(WidgetTester tester, {Future<void> Function(WidgetTester) settle = _settle}) async {
  await tester.tap(find.byType(ViewerOptionsButton));
  await settle(tester);
  final item = find.text('PDF tools');
  if (item.evaluate().isEmpty) {
    await tester.tapAt(const Offset(2, 2));
    await settle(tester);
    return false;
  }
  await tester.tap(item);
  await settle(tester);
  return true;
}

/// The ids of the tools the viewer offers, in sheet order; the sheet is closed again.
Future<List<String>> pdfToolsOffered(WidgetTester tester, {Future<void> Function(WidgetTester) settle = _settle}) async {
  if (!await openPdfTools(tester, settle: settle)) return const [];
  final rows = find.byWidgetPredicate((w) => w is DovoListTile && w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('pdf-viewer-'));
  final ids = [for (final e in rows.evaluate()) (e.widget.key! as ValueKey<String>).value.substring('pdf-viewer-'.length)];
  Navigator.of(rows.evaluate().first).pop();
  await settle(tester);
  return ids;
}

/// Opens the sheet and taps the tool [id] (`organise`, `annotate`, `sign`, `merge`, `compress`).
Future<void> tapPdfTool(WidgetTester tester, String id, {Future<void> Function(WidgetTester) settle = _settle}) async {
  expect(await openPdfTools(tester, settle: settle), isTrue, reason: 'the viewer offers PDF tools');
  await tester.tap(find.byKey(ValueKey('pdf-viewer-$id')));
  await settle(tester);
}
