// OWNER: AIS-26
//
// The AIS-26 surfaces on the PR matrix (280×500 @1.35, 568×320 @1.35, the keyboard inset, iPad and
// desktop; the full ARCH §17.9 matrix with DANAVIEW_SURFACE_MATRIX=full): no overflow, the owner UI
// rules and neutral borders for the Style section's preset row (with "Modified") and the presets
// sheet (both grids, a long user preset name, the in-use / modified / missing-font badges), tiles
// inside the screen width and wrapping into more columns on wide screens, 44 px targets.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/editor/panels/presets/presets_sheet.dart';
import 'package:danaview_editor/src/editor/state/presets_controller.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart';

import '../../support/support.dart';
import 'presets_rig.dart';

void _check(WidgetTester tester) {
  expectNoOverflow(tester);
  expectOwnerUiRules(tester);
}

void _inside(WidgetTester tester, Finder finder, EditorSurface surface) {
  for (final e in finder.evaluate()) {
    final box = e.renderObject! as RenderBox;
    final r = box.localToGlobal(Offset.zero) & box.size;
    expect(r.left, greaterThanOrEqualTo(-0.5), reason: '$finder');
    expect(r.right, lessThanOrEqualTo(surface.size.width + 0.5), reason: '$finder');
  }
}

void main() {
  test('grid columns: one on phones, several on wide screens, never below the tile minimum', () {
    expect(presetGridOf(248).columns, 1);
    expect(presetGridOf(320).columns, 2);
    expect(presetGridOf(1200).columns, 7);
    for (final w in [248.0, 300.0, 520.0, 800.0, 1248.0]) {
      final g = presetGridOf(w);
      expect(g.tileWidth * g.columns + presetTileGap * (g.columns - 1), lessThanOrEqualTo(w), reason: '$w');
      if (g.columns > 1) expect(g.tileWidth, greaterThanOrEqualTo(presetTileMinWidth), reason: '$w');
    }
  });

  testTranscriptSurfaces('style row and presets sheet', (tester, surface) async {
    final store = PresetsWorld().store();
    final rig = await pumpPresetsRig(tester, store: store, surface: surface);
    final long = await store.save('A very long preset name that keeps going for narrow phones', const SubtitlePresetValues(style: SubtitleStyle(fontFamily: missingFontId)));
    await store.save('Short', const SubtitlePresetValues(position: SubtitlePosition.top));
    await settle(rig, () => rig.container.read(presetsControllerProvider.notifier).refresh());
    const p = BuiltInSubtitlePresets.karaoke;
    rig.editor
      ..apply(applyPresetCommand(Tr.t, p))
      ..apply(SetSubtitleStyle(Tr.t, p.values.style.copyWith(fontSizePt: 50)));
    await tester.pump();

    await tester.ensureVisible(find.byKey(PresetsKeys.styleRow, skipOffstage: false));
    await tester.pump();
    _check(tester);
    expectNeutralBorders(tester);
    expect(find.byKey(PresetsKeys.styleModified), findsOneWidget);
    _inside(tester, find.byKey(PresetsKeys.open), surface);
    expect(tester.getSize(find.byKey(PresetsKeys.open)).height, greaterThanOrEqualTo(44));

    await openSheet(rig);
    _check(tester);
    expectNeutralBorders(tester);
    expect(find.byKey(PresetsKeys.modified(p.id)), findsOneWidget);
    for (final id in [p.id, long.id]) {
      await tester.ensureVisible(find.byKey(PresetsKeys.tile(id), skipOffstage: false));
      await tester.pump();
      _check(tester);
      _inside(tester, find.byKey(PresetsKeys.tile(id)), surface);
      _inside(tester, find.byKey(PresetsKeys.menu(id)), surface);
      expect(tester.getSize(find.byKey(PresetsKeys.menu(id))).height, greaterThanOrEqualTo(44));
    }
    expect(find.byKey(PresetsKeys.missingFont(long.id)), findsOneWidget);
    _inside(tester, find.byKey(PresetsKeys.save), surface);

    // Wide screens wrap the built-ins into several columns on one row.
    final first = tester.getRect(find.byKey(PresetsKeys.tile(BuiltInSubtitlePresets.all[0].id)));
    final second = tester.getRect(find.byKey(PresetsKeys.tile(BuiltInSubtitlePresets.all[1].id)));
    final sheetWidth = tester.getSize(find.byKey(PresetsKeys.builtInGrid)).width;
    if (presetGridOf(sheetWidth).columns > 1) {
      expect(second.top, first.top, reason: 'tiles share a row');
    } else {
      expect(second.top, greaterThan(first.top));
    }
  });
}
