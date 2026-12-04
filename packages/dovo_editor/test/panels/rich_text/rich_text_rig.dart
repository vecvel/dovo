// OWNER: AIS-18
//
// Helpers of the rich text tests over AIS-17's transcript rig (the real captions panel in the real
// inspector, a real EditorController over FakeEditorEngine, lane T with t1…t4 and speaker Ana).

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_editor/src/editor/contracts/contracts.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';

import '../transcript/transcript_rig.dart';

export '../transcript/transcript_rig.dart';

/// The cue section route of [cue] on lane T.
SubtitlesInspector cueRoute(ItemId cue) => SubtitlesInspector(track: Tr.t, cue: cue, section: SubtitlesPanelSection.cue);

/// Scrolls [k] into view and taps it.
Future<void> tapKey(WidgetTester tester, Key k) async {
  await tester.ensureVisible(find.byKey(k, skipOffstage: false));
  await tester.pump();
  await tester.tap(find.byKey(k));
  await tester.pump();
  await tester.pump();
}

/// Lane T of the rig's project.
Track laneT(TranscriptRig rig) => rig.project.tracks.firstWhere((t) => t.id == Tr.t);

/// Runs [body] and expects exactly one more history entry.
Future<void> expectOneEntry(TranscriptRig rig, Future<void> Function() body, {String? reason}) async {
  final before = rig.entries;
  await body();
  expect(rig.entries, before + 1, reason: reason);
}
