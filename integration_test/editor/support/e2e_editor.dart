// OWNER: QA-00
// FIX-M1 (QA-02 M-1): close() waits for an idle save first.
// FIX-QA00-R7 (QA-02 M-4, M-14): tapTile scrolls the tablet ToolRail; close() dismisses "export interrupted".
//
// Editor driver of the E2E suite: creates projects through the New project sheet (the Files picker
// answered by `E2ePicker`), attaches to the open `EditorScreen`, runs editor actions through the
// same `EditorActionRegistry` the tool tiles, context menus and shortcuts use, sends hardware-keyboard
// and pointer events, seeks with exact engine acks and reads frame barcodes from
// `PreviewSession.debugCaptureFrame` (ENG-05 reader).

// ignore_for_file: implementation_imports

import 'dart:math' as math;

import 'package:dovo_editor/dovo_editor.dart';
import 'package:dovo_editor/src/editor/actions/editor_action_registry.dart';
import 'package:dovo_editor/src/editor/contracts/action_binding.dart' show EditorActionContext, EditorActionSource;
import 'package:dovo_editor/src/editor/contracts/action_ids.dart';
import 'package:dovo_editor/src/editor/flows/import_media_sheet.dart' show ImportMediaSheet;
import 'package:dovo_editor/src/editor/layout/editor_shell_strings.dart' show EditorShellStrings;
import 'package:dovo_editor/src/editor/state/editor_controller.dart';
import 'package:dovo_editor/src/editor/state/editor_session.dart';
import 'package:dovo_editor/src/editor/state/editor_state.dart';
import 'package:dovo_editor/src/editor/state/playhead_controller.dart';
import 'package:dovo_editor/src/editor/state/transport_controller.dart';
import 'package:dovo_editor/src/editor/timeline/render_timeline_canvas.dart' show TimelineCanvas;
import 'package:dovo_editor/src/editor/timeline/timeline_gestures.dart';
import 'package:dovo_editor/src/editor/timeline/timeline_hit.dart';
import 'package:dovo_editor/src/editor/timeline/timeline_metrics.dart' show TimelineMetrics;
import 'package:dovo_editor/src/editor/timeline/timeline_viewport.dart' show TimelineViewportController;
import 'package:dovo_editor/src/editor/toolbar/tool_grid.dart' show ToolGrid;
import 'package:dovo_editor/src/editor/toolbar/tool_rail.dart' show ToolRail;
import 'package:dovo_editor/src/editor/toolbar/tool_strip.dart' show ToolStrip;
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/ops.dart';
import 'package:dovo_editor_engine/testing.dart';
import 'package:dovo_render/dovo_render.dart';
import 'package:dovo_render/plan.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show Scrollable, ScrollableState, ValueKey;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'e2e_app.dart';

/// One decoded preview frame.
final class E2eFrame {
  /// Creates a frame.
  const E2eFrame(this.rgba, this.width, this.height);

  /// RGBA bytes.
  final Uint8List rgba;

  /// Width in pixels.
  final int width;

  /// Height in pixels.
  final int height;

  /// The ENG-05 barcode of the frame.
  FrameBarcodeReading get barcode => FrameBarcode.read(rgba, width: width, height: height);

  /// Mean luma (0..255) of the whole frame (black-frame checks).
  double get meanLuma {
    var sum = 0;
    var n = 0;
    for (var i = 0; i + 3 < rgba.length; i += 4 * 16) {
      sum += (rgba[i] * 299 + rgba[i + 1] * 587 + rgba[i + 2] * 114) ~/ 1000;
      n++;
    }
    return n == 0 ? 0 : sum / n;
  }

  /// RGBA of the pixel at ([x], [y]).
  (int, int, int, int) pixel(int x, int y) {
    final o = (y * width + x) * 4;
    return (rgba[o], rgba[o + 1], rgba[o + 2], rgba[o + 3]);
  }
}

/// Driver of one open project.
final class E2eEditor {
  E2eEditor._(this.tester, this.id);

  /// The tester.
  final WidgetTester tester;

  /// The open project.
  final ProjectId id;

  // ---------------------------------------------------------------------------------------------
  // Opening
  // ---------------------------------------------------------------------------------------------

  /// Creates a project through Projects › New project › Files with [media] (absolute sandbox paths)
  /// named [name], and returns the driver of the editor that opens. Starts from Home or Projects.
  static Future<E2eEditor> createProject(WidgetTester tester, {required String name, required List<String> media}) async {
    if (find.byType(ProjectsScreen).evaluate().isEmpty) await E2eApp.openProjectsFromHome(tester);
    await E2eApp.tapKey(tester, 'projects-new');
    await E2eApp.waitKey(tester, 'new-project-sheet');
    E2eApp.world.engine.picker.queue(media);
    await E2eApp.tapKey(tester, 'new-project-files');
    for (final path in media) {
      await E2eApp.waitKey(tester, 'new-project-pick-${Uri.file(path)}');
    }
    await E2eApp.enterText(tester, 'new-project-name', name);
    await E2eApp.tapKey(tester, 'new-project-create');
    bool editorOpen() => find.byType(EditorScreen).evaluate().isNotEmpty;
    // The sheet going away without the editor opening (QA-07 D3) fails at once with the screen,
    // instead of after the two-minute wait.
    var sheetGoneSince = 0;
    bool sheetGone() {
      if (E2eApp.hasKey('new-project-sheet') || find.byType(ImportMediaSheet).evaluate().isNotEmpty || editorOpen()) {
        sheetGoneSince = 0;
        return false;
      }
      return ++sheetGoneSince > 40;
    }

    while (!editorOpen()) {
      await E2eApp.pumpUntil(
        tester,
        () {
          if (sheetGone()) {
            throw TestFailure('The New project sheet closed without opening the editor of "$name"\n${E2eApp.describeScreen()}');
          }
          return editorOpen() || E2eApp.hasKey('import-finish');
        },
        what: 'the editor of the new project "$name"',
        timeout: const Duration(minutes: 2),
      );
      // A summary with problems waits for "Open project".
      if (!editorOpen()) await E2eApp.tapKey(tester, 'import-finish', ifStillThere: true);
    }
    return attach(tester);
  }

  /// Attaches to the `EditorScreen` on screen and waits until it is ready with a live preview.
  static Future<E2eEditor> attach(WidgetTester tester, {bool waitPreview = true}) async {
    await E2eApp.pumpUntil(tester, () => find.byType(EditorScreen).evaluate().isNotEmpty, what: 'EditorScreen');
    final screen = tester.widget<EditorScreen>(find.byType(EditorScreen).last);
    final e = E2eEditor._(tester, screen.projectId);
    await e.waitReady(waitPreview: waitPreview);
    return e;
  }

  /// Opens the project card [id] on the Projects screen.
  static Future<E2eEditor> openFromProjects(WidgetTester tester, ProjectId id) async {
    if (find.byType(ProjectsScreen).evaluate().isEmpty) await E2eApp.openProjectsFromHome(tester);
    await E2eApp.tapKey(tester, 'project-card-$id');
    return attach(tester);
  }

  /// Waits until the controller is ready and the preview shows frames.
  Future<void> waitReady({bool waitPreview = true}) => E2eApp.pumpUntil(
        tester,
        () {
          final s = state;
          if (s.phase == EditorPhase.failed) throw TestFailure('The editor failed to open: ${s.failure}');
          return s.isReady && (!waitPreview || (s.preview.phase == PreviewPhase.ready && session.preview != null));
        },
        what: 'the editor to be ready',
        timeout: const Duration(seconds: 60),
      );

  /// Closes the editor through the top bar's close button and waits until it is gone.
  ///
  /// FIX-M1 (QA-02 M-1): it first waits until the save is idle ([waitSaveIdle]), so a heavy
  /// project on a loaded device never races the close flush. "Still saving" (the flush outlived
  /// the tier timeout) is waited out: that dialog leaves on its own when the save lands. "Couldn't
  /// save your latest changes" fails at once with the save state.
  ///
  /// FIX-QA00-R7 (QA-02 M-14): an "export interrupted" sheet left by an earlier run (a death phase,
  /// no fresh install) sits on top of the editor and takes the Close tap. It is dismissed with its
  /// Close (`export-interrupted-close`; the record stays for the next export) before the close, and
  /// again if it shows up while the editor is closing (bounded).
  Future<void> close() async {
    await waitSaveIdle();
    for (var attempt = 0;; attempt++) {
      await _dismissExportInterrupted();
      await E2eApp.tap(tester, find.bySemanticsLabel('Close editor'), what: 'Close editor');
      var interrupted = false;
      await E2eApp.pumpUntil(
        tester,
        () {
          if (find.text(EditorShellStrings.leaveTitle).evaluate().isNotEmpty) {
            throw TestFailure('Closing the editor could not save (save: ${_saveOrGone()})\n${E2eApp.describeScreen()}');
          }
          if (find.byType(EditorScreen).evaluate().isEmpty) return true;
          interrupted = _exportInterruptedShown();
          return interrupted;
        },
        what: 'the editor to close',
        timeout: const Duration(seconds: 60),
      );
      if (!interrupted) return;
      if (attempt >= 2) {
        throw TestFailure('The "export interrupted" sheet kept coming back while closing\n${E2eApp.describeScreen()}');
      }
    }
  }

  static const _exportInterruptedClose = 'export-interrupted-close';

  bool _exportInterruptedShown() =>
      find.byKey(const ValueKey<String>(_exportInterruptedClose)).hitTestable().evaluate().isNotEmpty;

  /// Closes the "export interrupted" sheet (keys `export-interrupted-close` /
  /// `export-start-again`) when it is on screen, and waits until it is gone.
  Future<void> _dismissExportInterrupted() async {
    if (!_exportInterruptedShown()) return;
    await E2eApp.tapKey(tester, _exportInterruptedClose, ifStillThere: true);
    await E2eApp.pumpUntil(
      tester,
      () => find.byKey(const ValueKey<String>(_exportInterruptedClose)).evaluate().isEmpty,
      what: 'the "export interrupted" sheet to close',
    );
  }

  /// Waits until no save is running or pending: unsaved edits are saved now (as ⌘S would, without
  /// the toast), then the state must reach saved/clean. A failed save fails the test at once.
  Future<void> waitSaveIdle({Duration timeout = const Duration(seconds: 90)}) async {
    var requested = false;
    await E2eApp.pumpUntil(
      tester,
      () {
        final save = state.save;
        switch (save.phase) {
          case SavePhase.clean || SavePhase.saved || SavePhase.readOnly:
            return true;
          case SavePhase.failed:
            throw TestFailure('The project could not be saved before closing: $save');
          case SavePhase.edited:
            if (!requested) {
              requested = true;
              controller.saveNow().ignore();
            }
            return false;
          case SavePhase.saving:
            return false;
        }
      },
      what: 'the save to be idle before closing',
      timeout: timeout,
    );
  }

  String _saveOrGone() {
    try {
      return '${state.save}';
    } on Object {
      return 'editor gone';
    }
  }

  // ---------------------------------------------------------------------------------------------
  // State
  // ---------------------------------------------------------------------------------------------

  /// The app container.
  ProviderContainer get container => E2eApp.container(tester);

  /// The editor controller.
  EditorController get controller => container.read(editorControllerProvider(id).notifier);

  /// The editor state.
  EditorState get state => container.read(editorControllerProvider(id));

  /// The open session (preview, plan sync).
  EditorSession get session => container.read(editorSessionProvider(id));

  /// The project as edited now.
  EditProject get project => state.project ?? (throw StateError('no project'));

  /// The project frame rate.
  FrameRate get rate => project.settings.frameRate;

  /// The playhead.
  PlayheadController get playhead => container.read(playheadProvider(id));

  /// Transport.
  TransportController get transport => container.read(transportProvider(id));

  /// Timeline viewport (zoom).
  TimelineViewportController get viewport => container.read(viewportProvider(id));

  /// The live preview.
  PreviewSession get preview => session.preview ?? (throw StateError('no preview session'));

  /// Tracks of [kind].
  List<Track> tracksOf(TrackKind kind) => [for (final t in project.tracks) if (t.kind == kind) t];

  /// The main video track.
  Track get mainTrack => project.timeline.mainTrack ?? (throw StateError('no main track'));

  /// Every item of type [T] on the timeline.
  List<T> items<T extends TimelineItem>() => [
        for (final t in project.tracks)
          for (final i in t.items)
            if (i is T) i,
      ];

  /// The track holding [item].
  Track trackOf(ItemId item) => project.tracks.firstWhere((t) => t.items.any((i) => i.id == item));

  /// The item [item] as it is now.
  TimelineItem item(ItemId item) => project.tracks.expand((t) => t.items).firstWhere((i) => i.id == item);

  /// The media asset of [clip].
  MediaAsset assetOf(MediaClip clip) => project.pool[clip.media] ?? (throw StateError('no asset ${clip.media}'));

  /// Pumps until [ready] holds on the project.
  Future<void> waitProject(bool Function(EditProject p) ready, {required String what, Duration timeout = const Duration(seconds: 30)}) =>
      E2eApp.pumpUntil(tester, () => ready(project), what: what, timeout: timeout);

  // ---------------------------------------------------------------------------------------------
  // Editing
  // ---------------------------------------------------------------------------------------------

  /// The action context of the open editor (as a tool tile would build it).
  EditorActionContext context([EditorActionSource source = EditorActionSource.toolTile]) => WidgetActionContext.container(
        projectId: id,
        context: tester.element(find.byType(EditorScreen).last),
        container: container,
        source: source,
      );

  /// Runs [action] through the registry and expects it to run.
  Future<void> invoke(EditorActionId action, {EditorActionSource source = EditorActionSource.toolTile}) async {
    final registry = container.read(editorActionRegistryProvider);
    final ctx = context(source);
    final result = registry.invoke(action, ctx);
    expect(result, EditorActionResult.ran,
        reason: '${action.name}: ${result.name}${result == EditorActionResult.disabled ? ' (${registry.spec(action).disabledReason(ctx)})' : ''}');
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  /// Applies [command] (the command the panel for it issues) and expects it to change the project.
  EditResult apply(EditCommand command) {
    final r = controller.apply(command);
    expect(r, isNot(isA<EditRejected>()), reason: '${command.label}: $r');
    return r;
  }

  /// Selects [item] (as a tap on its tile does).
  Future<void> select(ItemId item, {SelectMode mode = SelectMode.replace}) async {
    controller.select(item, mode: mode);
    await tester.pump();
  }

  /// Taps the tool tile keyed `tile.<key>` (`split`, `tool.media`, …). The tool surfaces are lazy
  /// lists that build only the tiles on screen: the phone's bottom `ToolStrip` (QA-02 s12:
  /// `tile.tool.format`), and the tablet's vertical `ToolRail`, which a landscape tablet cuts off at
  /// the timeline split (QA-02 M-4: Format and Filters are below the fold at 2560×1600). Each of
  /// them (and the compact `ToolGrid`) is scrolled until the tile is built; `E2eApp.tap` then
  /// scrolls it into view.
  Future<void> tapTile(String key) async {
    final tile = find.byKey(ValueKey<String>('tile.$key'));
    if (tile.evaluate().isEmpty) {
      for (final surface in [find.byType(ToolStrip), find.byType(ToolRail), find.byType(ToolGrid)]) {
        await _scrollToolSurfaceTo(surface, tile);
        if (tile.evaluate().isNotEmpty) break;
      }
    }
    await E2eApp.tap(tester, tile, what: 'tile.$key');
  }

  /// Scrolls the first Scrollable under [surface] from its start until [tile] is built (bounded).
  Future<void> _scrollToolSurfaceTo(Finder surface, Finder tile) async {
    final scrollable = find.descendant(of: surface, matching: find.byType(Scrollable));
    if (scrollable.evaluate().isEmpty) return;
    final position = tester.state<ScrollableState>(scrollable.first).position;
    position.jumpTo(position.minScrollExtent);
    await tester.pump();
    for (var i = 0; i < 60 && tile.evaluate().isEmpty; i++) {
      if (position.pixels >= position.maxScrollExtent) break;
      position.jumpTo(math.min(position.pixels + position.viewportDimension * 0.6, position.maxScrollExtent));
      await tester.pump();
    }
  }

  // ---------------------------------------------------------------------------------------------
  // Timeline drags (the canvas' drag delegate, with its snapping)
  // ---------------------------------------------------------------------------------------------

  /// Drags [item] (mouse) so that the pointer moves by [to] − its start: the timeline's own move
  /// path (`TimelineInteractionController`: snapping, then `MoveItems` in a transaction, one history
  /// entry on drop). [overshootPx] lands the pointer that many pixels off the exact target, so a
  /// snap has to pull it in.
  Future<void> dragMove(ItemId item, TimeUs to, {double overshootPx = 0}) async {
    final it = this.item(item);
    final lane = trackOf(item).id;
    final grabAt = it.start + it.duration ~/ 2;
    await _drag(
      TimelineDragKind.move,
      HitItem(item: item, lane: lane, time: grabAt, selected: state.selection.items.contains(item)),
      grabAt,
      grabAt + (to - it.start),
      overshootPx,
    );
  }

  /// Drags the [edge] trim handle of [item] to [to] (mouse).
  Future<void> dragTrim(ItemId item, TrimEdge edge, TimeUs to, {double overshootPx = 0}) async {
    final it = this.item(item);
    final from = edge == TrimEdge.start ? it.start : it.end;
    await _drag(TimelineDragKind.trim, HitTrimHandle(item: item, lane: trackOf(item).id, edge: edge), from, to, overshootPx);
  }

  Future<void> _drag(TimelineDragKind kind, TimelineHit hit, TimeUs from, TimeUs to, double overshootPx) async {
    final interaction = container.read(interactionProvider(id));
    final vp = viewport;
    // y = -1: above the lanes, so a move keeps its lane.
    Offset at(TimeUs t, [double dx = 0]) => Offset(vp.xOf(t) + dx, -1);
    final start = at(from);
    final ok = interaction.beginDrag(TimelineDragStart(kind: kind, hit: hit, position: start, time: from, deviceKind: PointerDeviceKind.mouse));
    expect(ok, isTrue, reason: 'the timeline refused to start a ${kind.name} drag');
    const steps = 10;
    for (var i = 1; i <= steps; i++) {
      final t = from + ((to - from) * i ~/ steps);
      final dx = i == steps ? overshootPx : 0.0;
      final p = at(t, dx);
      interaction.updateDrag(TimelineDragUpdate(position: p, time: vp.timeAt(p.dx), offset: p - start));
      await tester.pump(const Duration(milliseconds: 16));
    }
    interaction.endDrag();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  // ---------------------------------------------------------------------------------------------
  // Time and frames
  // ---------------------------------------------------------------------------------------------

  /// Exact seek to frame [k] of the project; returns the engine's ack.
  Future<SeekAck?> seekFrame(int k) => seekTo(rate.timeOfFrame(k));

  /// Exact seek to [t]; returns the engine's ack.
  ///
  /// Waits first until the plan sync is idle (QA-02 s04): the engine clamps a seek to the plan it
  /// holds, so a seek sent before a paste's or duplicate's patch is acked lands on the old last
  /// frame. Then checks that the engine showed the target frame.
  Future<SeekAck?> seekTo(TimeUs t) async {
    await waitPlanIdle();
    final ack = await E2eApp.pumpWhile(tester, playhead.seekExact(t), what: 'seek to $t');
    await E2eApp.pumpUntil(tester, () => !playhead.isSeeking, what: 'the seek to settle');
    if (ack != null) {
      final end = project.duration;
      final want = rate.frameIndexOf(rate.quantize(t.clamp(0, end)));
      // A seek to the end shows the last frame (the engines differ on which side of the end).
      final ok = t >= end ? <int>{want, want - 1} : <int>{want};
      expect(ok, contains(ack.displayedFrame), reason: 'seek to $t: the engine showed frame ${ack.displayedFrame}, not $want');
    }
    return ack;
  }

  /// Waits until the plan sync has nothing compiling, applying or scheduled.
  Future<void> waitPlanIdle({Duration timeout = const Duration(seconds: 30)}) async {
    final sync = session.planSync;
    if (sync == null) return;
    await E2eApp.pumpUntil(tester, () => !sync.busy, what: 'the plan to reach the engine (${sync.currentStatus.name})', timeout: timeout);
  }

  /// The project frame under the playhead.
  int get playheadFrame => rate.frameIndexOf(playhead.value);

  /// Captures the displayed frame.
  Future<E2eFrame> capture() async {
    final size = preview.frameSize.value;
    if (size == null) throw StateError('the preview has no frame size yet');
    final rgba = await E2eApp.pumpWhile(tester, preview.debugCaptureFrame(), what: 'debugCaptureFrame');
    return E2eFrame(rgba, size.width.round(), size.height.round());
  }

  /// The barcode of the displayed frame.
  Future<FrameBarcodeReading> barcode() async => (await capture()).barcode;

  /// Waits until playback stopped or started.
  Future<void> waitPlaying(bool playing) =>
      E2eApp.pumpUntil(tester, () => playhead.playing.value == playing, what: playing ? 'playback to start' : 'playback to stop');

  // ---------------------------------------------------------------------------------------------
  // Keyboard and pointer (scenario 12)
  // ---------------------------------------------------------------------------------------------

  /// Presses [key] with ⌘ (Command on Apple platforms, Ctrl elsewhere) and/or Shift.
  Future<void> key(LogicalKeyboardKey key, {bool command = false, bool shift = false}) async {
    final apple = defaultTargetPlatform == TargetPlatform.iOS || defaultTargetPlatform == TargetPlatform.macOS;
    final mod = apple ? LogicalKeyboardKey.metaLeft : LogicalKeyboardKey.controlLeft;
    if (command) await tester.sendKeyDownEvent(mod);
    if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(key);
    if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    if (command) await tester.sendKeyUpEvent(mod);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  /// The timeline canvas.
  Finder get canvas => find.byType(TimelineCanvas);

  /// Global position of time [t] on lane [lane], vertically centred in the lane.
  Offset laneAt(TrackId lane, TimeUs t) {
    final widget = tester.widget<TimelineCanvas>(canvas);
    final geo = TimelineCanvasGeometry(snapshot: widget.snapshot, metrics: widget.metrics ?? const TimelineMetrics(), viewport: widget.viewport);
    final index = widget.snapshot.lanes.indexWhere((l) => l.id == lane);
    expect(index, isNonNegative, reason: 'lane $lane is not on the canvas');
    final local = Offset(widget.viewport.xOf(t), geo.laneTop(index) + geo.stack.heights[index] / 2);
    return tester.getTopLeft(canvas) + local;
  }

  /// A mouse wheel event at [at] with [dy] (and Shift/⌘ held when asked).
  Future<void> wheel(Offset at, double dy, {bool shift = false, bool command = false}) async {
    final apple = defaultTargetPlatform == TargetPlatform.iOS;
    final mod = apple ? LogicalKeyboardKey.metaLeft : LogicalKeyboardKey.controlLeft;
    if (command) await tester.sendKeyDownEvent(mod);
    if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    final pointer = TestPointer(1, PointerDeviceKind.mouse);
    await tester.sendEventToBinding(pointer.hover(at));
    await tester.sendEventToBinding(pointer.scroll(Offset(0, dy)));
    if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    if (command) await tester.sendKeyUpEvent(mod);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));
  }

  /// A secondary-button (right) click at [at].
  Future<void> rightClick(Offset at) async {
    final g = await tester.startGesture(at, kind: PointerDeviceKind.mouse, buttons: kSecondaryMouseButton);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    await g.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }

  /// A mouse drag with the primary button from [from] to [to] (marquee, moves).
  Future<void> mouseDrag(Offset from, Offset to) async {
    final g = await tester.startGesture(from, kind: PointerDeviceKind.mouse, buttons: kPrimaryMouseButton);
    await tester.pump(const Duration(milliseconds: 50));
    const steps = 12;
    for (var i = 1; i <= steps; i++) {
      await g.moveTo(Offset.lerp(from, to, i / steps)!);
      await tester.pump(const Duration(milliseconds: 16));
    }
    await g.up();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
  }
}
