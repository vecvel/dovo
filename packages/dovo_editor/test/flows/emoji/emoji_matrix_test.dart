// OWNER: AIS-20
//
// The AIS-20 surfaces on the PR matrix (280×500 @1.35, 568×320 @1.35, the keyboard inset, iPad and
// desktop; the full ARCH §17.9 matrix with DOVO_SURFACE_MATRIX=full): the Karaoke sheet (with
// every highlight row shown), "Remove emojis" (with the empty-caption note), the review stepper,
// its finished state and the empty states. Each: no overflow, the owner UI rules (kit components,
// Figtree chrome, no round text buttons), near-transparent neutral borders, controls inside the
// screen width with targets of at least 44 px, and the wrapping texts (choices, counts, status)
// never truncated.

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_editor/src/editor/actions/editor_action_registry.dart';
import 'package:dovo_editor/src/editor/contracts/contracts.dart';
import 'package:dovo_editor/src/editor/flows/emoji/emoji_review_sheet.dart';
import 'package:dovo_editor/src/editor/flows/emoji/remove_emojis_sheet.dart';
import 'package:dovo_editor/src/editor/panels/subtitles/karaoke_section.dart';
import 'package:dovo_editor/src/editor/panels/subtitles_panel.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';

import '../../panels/karaoke/karaoke_rig.dart';
import '../../support/support.dart';

const SubtitleTrackData _styled = SubtitleTrackData(
  style: SubtitleStyle(outline: StrokeStyle(widthPt: 3)),
  karaoke: KaraokeSettings(
    mode: KaraokeMode.progressive,
    highlight: CueStyleOverride(color: 0xFF00E5FF, highlight: Opt.value(0xCC000000), outline: Opt.value(StrokeStyle(color: 0xFFFF4081, widthPt: 3))),
  ),
);

/// Opens [action] for lane [lane] through the registry (as a tool tile or shortcut would).
Future<KaraokeRig> _open(WidgetTester tester, EditorSurface surface, EditorActionId action, {TrackId lane = Kr.k, SubtitleTrackData data = const SubtitleTrackData()}) async {
  final rig = await KaraokeRig.pump(tester, surface: surface, data: data);
  rig.editor.selectAt(lane, -1);
  await tester.pump();
  final registry = rig.container.read(editorActionRegistryProvider);
  final ctx = WidgetActionContext.container(projectId: rig.id, context: tester.element(find.byType(SubtitlesPanel)), container: rig.container);
  expect(registry.spec(action).isEnabled(ctx), isTrue);
  registry.invoke(action, ctx);
  await rig.settle();
  return rig;
}

/// [k] is inside the screen width and at least 44 px tall (after scrolling it into view).
Future<void> _target(WidgetTester tester, Key k, EditorSurface surface) async {
  final f = find.byKey(k);
  await tester.ensureVisible(f);
  await tester.pump();
  final r = tester.getRect(f);
  expect(r.left, greaterThanOrEqualTo(-0.5), reason: '$k');
  expect(r.right, lessThanOrEqualTo(surface.size.width + 0.5), reason: '$k');
  expect(r.height, greaterThanOrEqualTo(44 - 0.01), reason: '$k height');
}

/// The text of [k] is shown in full once scrolled into view.
Future<void> _untruncated(WidgetTester tester, Key k) async {
  final f = find.byKey(k);
  await tester.ensureVisible(f);
  await tester.pump();
  final problems = fitsFullyProblems(tester, f).where((p) => p.contains('truncated')).toList();
  expect(problems, isEmpty, reason: problems.join('\n'));
}

void _rules(WidgetTester tester) {
  expectNoOverflow(tester);
  expectOwnerUiRules(tester);
  expectNeutralBorders(tester);
}

void main() {
  testKaraokeSurfaces('Karaoke sheet with every highlight row', (tester, surface) async {
    await _open(tester, surface, EditorActionId.karaokeSettings, data: _styled);
    expect(find.byType(KaraokeSection), findsOneWidget);
    _rules(tester);
    for (final k in [KaraokeSectionKeys.mode, KaraokeSectionKeys.estimate, KaraokeSectionKeys.loop, KaraokeSectionKeys.done]) {
      await _target(tester, k, surface);
    }
    await _untruncated(tester, KaraokeSectionKeys.counts);
    await _untruncated(tester, KaraokeSectionKeys.loopTarget);
    _rules(tester);
  });

  testKaraokeSurfaces('Karaoke sheet of an empty lane', (tester, surface) async {
    await _open(tester, surface, EditorActionId.karaokeSettings, lane: Kr.empty);
    _rules(tester);
    await _target(tester, KaraokeSectionKeys.loop, surface);
  });

  testKaraokeSurfaces('Remove emojis with the empty-caption note', (tester, surface) async {
    await _open(tester, surface, EditorActionId.removeEmojis);
    expect(find.byKey(RemoveEmojisKeys.emptied), findsOneWidget);
    _rules(tester);
    for (final k in [RemoveEmojisKeys.onlyAi, RemoveEmojisKeys.all, RemoveEmojisKeys.cancel, RemoveEmojisKeys.remove]) {
      await _target(tester, k, surface);
    }
    // Choice titles wrap (one-line button labels are measured with the test font, so not here).
    await _untruncated(tester, RemoveEmojisKeys.onlyAi);
    await _untruncated(tester, RemoveEmojisKeys.all);
    await _untruncated(tester, RemoveEmojisKeys.emptied);
  });

  testKaraokeSurfaces('Remove emojis on a lane without emojis', (tester, surface) async {
    await _open(tester, surface, EditorActionId.removeEmojis, lane: Kr.empty);
    expect(find.byKey(RemoveEmojisKeys.empty), findsOneWidget);
    _rules(tester);
    await _target(tester, RemoveEmojisKeys.cancel, surface);
  });

  testKaraokeSurfaces('Review emojis: a step, the status line and the finished state', (tester, surface) async {
    final rig = await _open(tester, surface, EditorActionId.reviewEmojis);
    _rules(tester);
    for (final k in [EmojiReviewKeys.previous, EmojiReviewKeys.next, EmojiReviewKeys.keep, EmojiReviewKeys.remove]) {
      await _target(tester, k, surface);
    }
    await _untruncated(tester, EmojiReviewKeys.position);
    // k3 holds only its emoji: removing it shows the status line.
    await rig.tapKey(EmojiReviewKeys.next);
    await rig.tapKey(EmojiReviewKeys.remove);
    expect(find.byKey(EmojiReviewKeys.status), findsOneWidget);
    _rules(tester);
    await _untruncated(tester, EmojiReviewKeys.status);
    // Three emojis are left and the step is on the second: two Keeps finish the review.
    for (var i = 0; i < 2; i++) {
      await rig.tapKey(EmojiReviewKeys.keep);
    }
    expect(find.byKey(EmojiReviewKeys.reviewed), findsOneWidget);
    _rules(tester);
    await _target(tester, EmojiReviewKeys.startOver, surface);
    await _target(tester, EmojiReviewKeys.done, surface);
  });

  testKaraokeSurfaces('Review emojis on a lane without emojis', (tester, surface) async {
    await _open(tester, surface, EditorActionId.reviewEmojis, lane: Kr.empty);
    expect(find.byKey(EmojiReviewKeys.empty), findsOneWidget);
    _rules(tester);
    await _target(tester, EmojiReviewKeys.done, surface);
  });
}
