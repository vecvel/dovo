// OWNER: AIS-16
//
// On-preview cue placement (AI_STUDIO_PLAN AIS-16, U13, §4.5):
// * `CueDragController`: which cues it applies to, snapping to the top/middle/bottom safe positions
//   and the horizontal centre within the 8/12 px tolerance, clamps, guides, alignment kept,
//   semantics steps;
// * in the preview (`ManipulationOverlay` over the real EditorController): dragging a placed cue
//   snaps with guides and one haptic per engagement and records one "Move caption" entry holding
//   one `SetCuePlacement` (the track keeps its position); free moves store custom Y and x; a cue on
//   the track default still moves its track (v1); the semantics actions move the caption.

import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_editor/src/editor/preview/cue_drag_controller.dart';
import 'package:dovo_editor/src/editor/preview/manipulation_overlay.dart';
import 'package:dovo_editor/src/editor/preview/snap_guides.dart';
import 'package:dovo_editor/src/editor/preview/text_overlay_layer.dart';
import 'package:dovo_editor_core/eval.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/ops.dart';
import 'package:dovo_render/plan.dart';

import '../../support/support.dart' show FakeProjectRepository;
import '../surface/preview_rig.dart';

const Size2 _canvas = Size2(1920, 1080);
const Size2 _block = Size2(600, 80);
const double _margin = subtitleSafeMargin * 1080;

SubtitleCue _cue({CuePlacement? placement}) =>
    SubtitleCue(id: const ItemId('it_cue'), start: 0, duration: 1000000, text: 'A caption', placement: placement);

CueDragController _drag({CuePlacement placement = const CuePlacement(vertical: CustomSubtitlePosition(0.5))}) =>
    CueDragController(cue: _cue(placement: placement), canvas: _canvas, block: _block, start: const Offset2(960, 540));

double _y(CuePlacement p) => (p.vertical! as CustomSubtitlePosition).yFraction;

ManipulationOverlayState _overlay(WidgetTester tester) => tester.state<ManipulationOverlayState>(find.byType(ManipulationOverlay));

/// The preview project with one caption whose placement is [placement] (null: track default).
EditProject Function(FakeProjectRepository repo) _project({CuePlacement? placement}) => (repo) {
      final base = previewProject(repo, withText: false, extra: const [AddCue(0, 'A caption', duration: 3 * s)]);
      if (placement == null) return base;
      final cue = base.tracks.firstWhere((t) => t.kind == TrackKind.subtitle).items.single.id;
      final edit = EditSession(base);
      final out = edit.apply(SetCuePlacement({cue}, placement));
      if (!out.changed) throw StateError('$out');
      final project = edit.committedProject;
      repo.seed(project);
      return project;
    };

SubtitleCue _cueIn(PreviewRig rig) =>
    rig.state.project!.tracks.firstWhere((t) => t.kind == TrackKind.subtitle).items.single as SubtitleCue;

ItemBox _boxOf(PreviewRig rig) =>
    boxAt(rig.state.project!, _cueIn(rig).id, 0, text: rig.container.read(previewTextEngineProvider))!;

void main() {
  group('CueDragController', () {
    test('applies to cues with their own vertical position or x only', () {
      expect(CueDragController.canDrag(_cue()), isFalse, reason: 'track default');
      expect(CueDragController.canDrag(_cue(placement: const CuePlacement(align: TextAlignH.left))), isFalse,
          reason: 'alignment only: still the track position');
      expect(CueDragController.canDrag(_cue(placement: const CuePlacement(vertical: SubtitlePosition.top))), isTrue);
      expect(CueDragController.canDrag(_cue(placement: const CuePlacement(x: 0.3))), isTrue);
      expect(CueDragController.canDrag(null), isFalse);
    });

    test('snaps to the top, middle and bottom safe positions with their guides', () {
      final d = _drag();
      final top = d.frameAt(Offset2(700, _margin + 40 + 5), tolerance: 8);
      expect(top.vertical, CueSnapPosition.top);
      expect(top.center.dy, _margin + 40);
      expect(top.placement.vertical, SubtitlePosition.top);
      expect(top.guides, {const SnapGuide(SnapAxis.horizontal, _margin, SnapTargetKind.safeMargin)});

      final mid = d.frameAt(const Offset2(700, 546), tolerance: 8);
      expect(mid.vertical, CueSnapPosition.middle);
      expect(mid.placement.vertical, const CustomSubtitlePosition(0.5));
      expect(mid.guides, {const SnapGuide(SnapAxis.horizontal, 540, SnapTargetKind.center)});

      final bottom = d.frameAt(Offset2(700, 1080 - _margin - 40 - 8), tolerance: 8);
      expect(bottom.vertical, CueSnapPosition.bottom);
      expect(bottom.placement.vertical, SubtitlePosition.bottom);
      expect(bottom.guides, {const SnapGuide(SnapAxis.horizontal, 1080 - _margin, SnapTargetKind.safeMargin)});
    });

    test('tolerance: 8 px with a pointer, 12 on touch, exclusive beyond', () {
      expect(CueDragSnap.toleranceFor(touch: false), 8);
      expect(CueDragSnap.toleranceFor(touch: true), 12);
      final d = _drag();
      expect(d.frameAt(const Offset2(700, 548), tolerance: 8).vertical, CueSnapPosition.middle);
      expect(d.frameAt(const Offset2(700, 548.01), tolerance: 8).vertical, isNull);
      expect(d.frameAt(const Offset2(700, 552), tolerance: 12).vertical, CueSnapPosition.middle);
    });

    test('free moves store custom Y and x; the alignment is kept', () {
      final d = _drag(placement: const CuePlacement(vertical: CustomSubtitlePosition(0.5), align: TextAlignH.right));
      final f = d.frameBy(const Offset2(-400, 200), tolerance: 8);
      expect(f.vertical, isNull);
      expect(f.centredX, isFalse);
      expect(f.guides, isEmpty);
      expect(f.center, const Offset2(560, 740));
      expect(f.placement, CuePlacement(vertical: const CustomSubtitlePosition(740 / 1080), x: 560 / 1920, align: TextAlignH.right));
    });

    test('the horizontal centre snaps (x inherits again) with the centre guide', () {
      final f = _drag().frameAt(const Offset2(966, 700), tolerance: 8);
      expect(f.centredX, isTrue);
      expect(f.center.dx, 960);
      expect(f.placement.x, isNull);
      expect(f.guides, {const SnapGuide(SnapAxis.vertical, 960, SnapTargetKind.center)});
    });

    test('x stays inside the safe margin; y on the canvas; snapping off moves freely', () {
      final d = _drag();
      final left = d.frameAt(const Offset2(-500, 2000), tolerance: 8);
      expect(left.center.dx, subtitleSafeMargin * 1920 + 300);
      expect(left.center.dy, 1080);
      expect(left.placement.vertical, const CustomSubtitlePosition(1));
      expect(left.placement.x, moreOrLessEquals((subtitleSafeMargin * 1920 + 300) / 1920));
      final free = d.frameAt(const Offset2(964, 543), tolerance: 8, snapping: false);
      expect(free.guides, isEmpty);
      expect(free.center, const Offset2(964, 543));
      final wide = CueDragController(cue: _cue(placement: const CuePlacement(x: 0.2)), canvas: _canvas, block: const Size2(1900, 80), start: const Offset2(960, 540));
      expect(wide.frameAt(const Offset2(100, 300), tolerance: 0).center.dx, 960, reason: 'wider than the safe area: centred');
    });

    test('semantics steps: up/down by 2 % of the height, to top/middle/bottom; x and alignment kept', () {
      final d = _drag(placement: const CuePlacement(vertical: CustomSubtitlePosition(0.5), x: 0.3, align: TextAlignH.left));
      expect(_y(d.stepped(dy: -CueDragSnap.step)), moreOrLessEquals(0.48));
      expect(_y(d.stepped(dy: CueDragSnap.step)), moreOrLessEquals(0.52));
      expect(d.stepped(to: CueSnapPosition.top), const CuePlacement(vertical: SubtitlePosition.top, x: 0.3, align: TextAlignH.left));
      expect(d.stepped(to: CueSnapPosition.middle).vertical, const CustomSubtitlePosition(0.5));
      expect(d.stepped(to: CueSnapPosition.bottom).vertical, SubtitlePosition.bottom);
      expect(d.commandFor(d.stepped(to: CueSnapPosition.top)).cues, {const ItemId('it_cue')});
    });

    test('the snapped placements land where cueAnchorOf puts them', () {
      final d = _drag();
      const data = SubtitleTrackData();
      for (final p in CueSnapPosition.values) {
        final f = d.frameAt(Offset2(960, d.yOf(p)), tolerance: 8);
        final anchored = cueAnchorOf(_cue(placement: f.placement), data, _block, _canvas).center;
        expect(anchored, f.center, reason: p.name);
      }
      final free = d.frameAt(const Offset2(500, 300), tolerance: 8);
      expect(cueAnchorOf(_cue(placement: free.placement), data, _block, _canvas).center.dx, moreOrLessEquals(500));
      expect(cueAnchorOf(_cue(placement: free.placement), data, _block, _canvas).center.dy, moreOrLessEquals(300));
    });
  });

  group('in the preview', () {
    int entries(PreviewRig rig) => rig.editor.session.historyEntries.length;

    testWidgets('a placed cue snaps to the top with guides and a haptic; one "Move caption" entry', (tester) async {
      final rig = await PreviewRig.pump(tester, project: _project(placement: const CuePlacement(vertical: CustomSubtitlePosition(0.5))));
      final box = _boxOf(rig);
      expect(box.center, const Offset2(960, 540));
      final yTop = _margin + box.base.height / 2;
      final g = await tester.startGesture(rig.canvas(960, 540));
      const steps = 8;
      final by = Offset(0, (yTop + 20 - 540) * 0.2);
      for (var i = 0; i < steps; i++) {
        await g.moveBy(by / steps.toDouble());
        await tester.pump(const Duration(milliseconds: 16));
      }
      final overlay = _overlay(tester);
      expect(overlay.isManipulating, isTrue);
      expect(overlay.shownGuides, containsAll([
        const SnapGuide(SnapAxis.horizontal, _margin, SnapTargetKind.safeMargin),
        const SnapGuide(SnapAxis.vertical, 960, SnapTargetKind.center),
      ]));
      expect(overlay.snapEngagements, greaterThanOrEqualTo(1));
      final engaged = overlay.snapEngagements;
      await g.moveBy(const Offset(0, 0.4));
      await tester.pump(const Duration(milliseconds: 16));
      expect(overlay.snapEngagements, engaged, reason: 'no haptic while the snap holds');
      await g.up();
      await tester.pump();
      final cue = _cueIn(rig);
      expect(cue.placement, const CuePlacement(vertical: SubtitlePosition.top));
      expect(rig.state.project!.tracks.firstWhere((t) => t.kind == TrackKind.subtitle).subtitle!.position, SubtitlePosition.bottom,
          reason: 'the track keeps its position');
      expect(entries(rig), 1, reason: 'one entry per drag');
      expect(rig.state.history.undoLabel, CueDragStrings.moveCaption);
      expect(overlay.shownGuides, isEmpty);
      expect(rig.editor.undo(), isTrue);
      expect(_cueIn(rig).placement, const CuePlacement(vertical: CustomSubtitlePosition(0.5)));
    });

    testWidgets('free moves (snapping off) store custom Y and x', (tester) async {
      final rig = await PreviewRig.pump(tester, project: _project(placement: const CuePlacement(vertical: CustomSubtitlePosition(0.5))));
      rig.editor.setModes((m) => m.copyWith(snapping: false));
      final g = await tester.startGesture(rig.canvas(960, 540));
      for (var i = 0; i < 6; i++) {
        await g.moveBy(const Offset(-80 / 6, 40 / 6));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await g.up();
      await tester.pump();
      final p = _cueIn(rig).placement!;
      expect((p.vertical! as CustomSubtitlePosition).yFraction, moreOrLessEquals(740 / 1080, epsilon: 1e-6));
      expect(p.x, moreOrLessEquals(560 / 1920, epsilon: 1e-6));
      expect(entries(rig), 1);
      expect(_boxOf(rig).center.dx, moreOrLessEquals(560, epsilon: 1e-6), reason: 'the box follows the placement');
    });

    testWidgets('a cue on the track default still moves its track (v1)', (tester) async {
      final rig = await PreviewRig.pump(tester, project: _project(placement: const CuePlacement(align: TextAlignH.left)));
      final box = _boxOf(rig);
      final g = await tester.startGesture(rig.canvas(box.center.dx, box.center.dy));
      for (var i = 0; i < 8; i++) {
        await g.moveBy(const Offset(0, -60 / 8));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await g.up();
      await tester.pump();
      expect(_cueIn(rig).placement, const CuePlacement(align: TextAlignH.left));
      expect(rig.state.project!.tracks.firstWhere((t) => t.kind == TrackKind.subtitle).subtitle!.position, isA<CustomSubtitlePosition>());
      expect(rig.state.history.undoLabel, ManipulationStrings.moveCaptions);
    });

    testWidgets('semantics: move caption up, down, to top, to middle, to bottom', (tester) async {
      final handle = tester.ensureSemantics();
      final rig = await PreviewRig.pump(tester, project: _project(placement: const CuePlacement(vertical: CustomSubtitlePosition(0.5), x: 0.4)));
      rig.editor.select(_cueIn(rig).id);
      await tester.pump();
      final finder = find.bySemanticsLabel(CueDragStrings.selectedCaption);
      expect(finder, findsOneWidget);
      void perform(String label) {
        final node = tester.getSemantics(finder);
        final action = node.getSemanticsData().customSemanticsActionIds!.map(CustomSemanticsAction.getAction).firstWhere((a) => a!.label == label)!;
        node.owner!.performAction(node.id, SemanticsAction.customAction, CustomSemanticsAction.getIdentifier(action));
      }

      final labels = tester.getSemantics(finder).getSemanticsData().customSemanticsActionIds!.map((i) => CustomSemanticsAction.getAction(i)!.label);
      expect(labels, containsAll([CueDragStrings.moveUp, CueDragStrings.moveDown, CueDragStrings.toTop, CueDragStrings.toMiddle, CueDragStrings.toBottom]));
      perform(CueDragStrings.moveUp);
      await tester.pump();
      expect(_y(_cueIn(rig).placement!), moreOrLessEquals(0.48, epsilon: 1e-9));
      perform(CueDragStrings.toTop);
      await tester.pump();
      expect(_cueIn(rig).placement, const CuePlacement(vertical: SubtitlePosition.top, x: 0.4));
      perform(CueDragStrings.toBottom);
      await tester.pump();
      expect(_cueIn(rig).placement!.vertical, SubtitlePosition.bottom);
      perform(CueDragStrings.toMiddle);
      await tester.pump();
      expect(_cueIn(rig).placement!.vertical, const CustomSubtitlePosition(0.5));
      perform(CueDragStrings.moveDown);
      await tester.pump();
      expect(_y(_cueIn(rig).placement!), moreOrLessEquals(0.52, epsilon: 1e-9));
      expect(entries(rig), 5);
      expect(rig.state.history.undoLabel, CueDragStrings.moveCaption);
      handle.dispose();
    });
  });
}
