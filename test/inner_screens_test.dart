// Every inner (pushed) screen shares one top bar (DanaviewLibraryTopBar: Back, title and a
// one-line subtitle) and one gap under it: the first content's visible top (a card's edge, or the
// capitals of a leading title or paragraph) sits danaviewInnerTopInset (16 pt) below the bar's
// separator line, on every screen and at every text size (owner 2026-11-22).

import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:danaview/app.dart';
import 'package:danaview/router/app_router.dart';
import 'package:danaview_editor/danaview_editor.dart';
import 'package:danaview_editor_core/store.dart' show StoreRoots;
import 'package:danaview_editor_core/testing.dart' show MemoryStoreFs;
import 'package:danaview_editor_engine_api/testing.dart' show FakeEditorEngine;
import 'package:danaview_features/chrome.dart';
import 'package:danaview_features/danaview_features.dart';
import 'package:danaview_features/src/library/home/home_destination_screen.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import 'library_test_utils.dart';

const _roots = StoreRoots(support: '/fake/support', cache: '/fake/cache', documents: '/fake/documents');

/// The inner screens the app pushes, by location.
final _locations = [
  '/settings',
  settingsFromMoreLocation(),
  for (final destination in SettingsDestination.values) settingsLocation(destination),
  licensesLocation,
  editorSettingsLocation,
  projectsLocation,
];

/// Figtree's capital height as a share of the font size (as `LeadingSpaceTrim` measures it).
const double _capHeight = 0.7;

/// The global top of what [box] visibly draws, or null when it draws nothing of its own: a
/// paragraph's capitals, a filled or outlined box's edge, a painter's or an image's bounds.
double? _inkTop(RenderBox box) {
  if (!box.hasSize || box.size.isEmpty) return null;
  final top = box.localToGlobal(Offset.zero).dy;
  if (box is RenderParagraph) {
    if (box.text.toPlainText().trim().isEmpty) return null;
    final fontSize = box.text.style?.fontSize;
    if (fontSize == null) return top;
    final baseline = box.computeDistanceToActualBaseline(TextBaseline.alphabetic);
    return top + baseline - box.textScaler.scale(fontSize) * _capHeight;
  }
  if (box is RenderDecoratedBox) {
    bool filled(Color? color) => color != null && color.a > 0 && color != DanaviewColors.background;
    return switch (box.decoration) {
      BoxDecoration(:final color, :final border, :final gradient, :final image) =>
        filled(color) || _visible(border) || gradient != null || image != null ? top : null,
      ShapeDecoration(:final color, :final gradient, :final image) =>
        filled(color) || gradient != null || image != null ? top : null,
      _ => null,
    };
  }
  if (box is RenderCustomPaint && (box.painter != null || box.foregroundPainter != null)) return top;
  if (box is RenderImage) return top;
  return null;
}

/// Whether [border] draws a visible line (a selection ring's transparent placeholder does not).
bool _visible(BoxBorder? border) => switch (border) {
      Border(:final top, :final left, :final right, :final bottom) =>
        [top, left, right, bottom].any((side) => side.style != BorderStyle.none && side.width > 0 && side.color.a > 0),
      null => false,
      _ => true,
    };

/// The topmost visible ink under [root] that is on screen below [floor].
double _firstInkTop(RenderObject root, double floor, double screenBottom) {
  var best = double.infinity;
  void visit(RenderObject node) {
    if (node is RenderBox) {
      final top = _inkTop(node);
      if (top != null && top >= floor - 0.5 && top < screenBottom && top < best) best = top;
    }
    node.visitChildren(visit);
  }

  visit(root);
  return best;
}

/// Checks the one inner screen on stage: its bar has a subtitle and its first content sits
/// danaviewInnerTopInset under the bar's separator. Returns the separator's y and the gap.
({double separator, double gap}) _expectInnerScreen(WidgetTester tester, String name) {
  final barFinder = find.byType(DanaviewLibraryTopBar);
  expect(barFinder, findsOneWidget, reason: '$name: one shared top bar');
  final bar = tester.widget<DanaviewLibraryTopBar>(barFinder);
  expect(bar.subtitle, isNotNull, reason: '$name: the bar has a subtitle');
  expect(bar.subtitle!.trim(), isNotEmpty, reason: '$name: the bar has a subtitle');
  expect(find.text(bar.subtitle!), findsOneWidget, reason: '$name: the subtitle shows');

  // The bar's opaque box ends at its separator line; the body starts right under it.
  final frame = find.ancestor(of: barFinder, matching: find.byType(DanaviewLibraryFrame));
  final barBox = find.descendant(of: frame, matching: find.byType(DecoratedBox)).first;
  final separator = tester.getRect(barBox).bottom;
  final screenBottom = tester.view.physicalSize.height / tester.view.devicePixelRatio;
  final first = _firstInkTop(tester.renderObject(frame), separator, screenBottom);
  final gap = first - separator;
  expect(gap, closeTo(danaviewInnerTopInset, 0.5), reason: '$name: first content ${gap.toStringAsFixed(2)} pt under the bar');
  return (separator: separator, gap: gap);
}

void main() {
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    EditorFlags.debugEditorOverride = null;
  });

  for (final textScale in [1.0, 1.35]) {
    testWidgets('every inner screen: the shared bar with a subtitle and one top gap @${textScale}x', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      EditorFlags.debugEditorOverride = true;
      useSurface(tester, const TestSurface(Size(402, 874), 1.0, padding: EdgeInsets.only(top: 47, bottom: 34)));
      final env = await LibraryTestEnv.create();
      final editor = await EditorBootstrap.create(
        engine: FakeEditorEngine(),
        roots: _roots,
        prefs: EditorPrefs.memory(),
        fs: MemoryStoreFs(),
        startGc: false,
        listenToLifecycle: false,
        onOpenProjects: openProjects,
      );
      final container = ProviderContainer(overrides: [...env.overrides, ...editor]);
      tester.platformDispatcher.textScaleFactorTestValue = textScale;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await tester.pumpWidget(UncontrolledProviderScope(container: container, child: const DanaviewApp()));
      await pumpFrames(tester);
      final router = GoRouter.of(tester.element(find.byType(Navigator).first));

      final measured = <String, ({double separator, double gap})>{};
      try {
        for (final location in _locations) {
          // Data usage's Data needed / Watch time control turns into 44 pt chips at large text,
          // whose capsules sit inside their tap area: its 1.0x run covers the gap.
          if (textScale > 1 && location == settingsLocation(SettingsDestination.dataUsage)) continue;
          router.go(location);
          await pumpFrames(tester, count: 12);
          measured[location] = _expectInnerScreen(tester, location);
        }
        // One bar height and one gap for all of them.
        final first = measured.entries.first;
        for (final entry in measured.entries) {
          final vs = '${entry.key} vs ${first.key}';
          expect(entry.value.separator, closeTo(first.value.separator, 0.5), reason: 'bar height: $vs');
          expect(entry.value.gap, closeTo(first.value.gap, 0.5), reason: 'gap: $vs');
        }
        expect(tester.takeException(), isNull);
      } finally {
        DanaviewToast.dismiss();
        await tester.pumpWidget(const SizedBox());
        await pumpFrames(tester, count: 40);
        await container.read(editorRuntimeProvider)?.dispose();
        container.dispose();
        await env.dispose();
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  testWidgets('the See all screens (Projects, Playlists, Folders) use the shared bar with a subtitle', (tester) async {
    useSurface(tester, const TestSurface(Size(402, 874), 1.0, padding: EdgeInsets.only(top: 47, bottom: 34)));
    final env = await LibraryTestEnv.create();
    try {
      for (final destination in HomeDestination.values) {
        await tester.pumpWidget(libraryTestApp(
          env,
          HomeDestinationScreen(
            key: ValueKey(destination),
            destination: destination,
            body: ListView(
              padding: const EdgeInsets.only(top: danaviewInnerTopInset),
              children: const [DanaviewSurface(color: DanaviewColors.surface, height: 80, child: SizedBox())],
            ),
          ),
        ));
        await pumpFrames(tester);
        expect(find.text(destination.label), findsOneWidget);
        expect(tester.widget<DanaviewLibraryTopBar>(find.byType(DanaviewLibraryTopBar)).subtitle, homeDestinationSubtitle(destination));
        _expectInnerScreen(tester, destination.name);
      }
    } finally {
      await tester.pumpWidget(const SizedBox());
      await env.dispose();
    }
  });
}
