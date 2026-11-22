// OWNER: AIS-19
//
// The timing tools on the PR matrix (280×500 @1.35, 568×320 @1.35, the keyboard inset, iPad and
// desktop; the full ARCH §17.9 matrix with DANAVIEW_SURFACE_MATRIX=full): no overflow, every
// control inside the screen and the owner UI rules (kit components, Figtree chrome), for an
// editable cue, a cue after a notice and a cue on a locked lane (disabled).

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/editor/panels/transcript/timing_tools.dart';

import '../../support/support.dart';
import 'timing_rig.dart';

void _insideWidth(WidgetTester tester, Finder finder, EditorSurface surface) {
  for (final e in finder.evaluate()) {
    final box = e.renderObject! as RenderBox;
    final r = box.localToGlobal(Offset.zero) & box.size;
    expect(r.left, greaterThanOrEqualTo(-0.5), reason: '$finder');
    expect(r.right, lessThanOrEqualTo(surface.size.width + 0.5), reason: '$finder');
    expect(r.height, greaterThanOrEqualTo(44 - 0.5), reason: '$finder is a 44 px target');
  }
}

void _allInside(WidgetTester tester, EditorSurface surface) {
  for (final k in [
    for (final edge in CueEdge.values)
      for (final step in TimingStep.values) TimingToolsKeys.nudge(edge, step),
    TimingToolsKeys.toPlayhead(CueEdge.start),
    TimingToolsKeys.toPlayhead(CueEdge.end),
    TimingToolsKeys.snap,
    TimingToolsKeys.split,
    TimingToolsKeys.mergePrevious,
    TimingToolsKeys.mergeNext,
  ]) {
    _insideWidth(tester, find.byKey(k, skipOffstage: false), surface);
  }
}

void main() {
  testTimingSurfaces('timing tools of an editable cue', (tester, surface) async {
    await TimingRig.pump(tester, surface: surface, cue: Tm.b);
    expectNoOverflow(tester);
    expectOwnerUiRules(tester);
    _allInside(tester, surface);
  });

  testTimingSurfaces('timing tools after a notice', (tester, surface) async {
    final rig = await TimingRig.pump(tester, surface: surface, cue: Tm.b);
    await rig.tap(TimingToolsKeys.snap);
    expect(find.text(TimingStrings.nothingToSnapTo), findsOneWidget);
    expectNoOverflow(tester);
    expectOwnerUiRules(tester);
  });

  testTimingSurfaces('timing tools of a locked cue', (tester, surface) async {
    await TimingRig.pump(tester, surface: surface, cue: Tm.l1, track: Tm.locked);
    expectNoOverflow(tester);
    expectOwnerUiRules(tester);
    _allInside(tester, surface);
  });
}
