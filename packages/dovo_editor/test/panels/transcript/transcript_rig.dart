// OWNER: AIS-17
// EXTENDED: AIS-26 (TranscriptRig.pump takes extra overrides)
//
// A rig for the transcript tests: the editor harness with a real EditorController opened over
// FakeEditorEngine at 30 fps, and the captions panel placed in the inspector region by the real
// InspectorHost / InspectorDock (as UX-31's rig), with rich cues.
//
// Lanes (bottom to top): the main video lane (one clip), the locked subtitle lane L (one cue), the
// empty subtitle lane E and the topmost lane T with speakers [Ana]:
//   t1 1–3 s  "Hello brave world"  bold on "brave" (graphemes 6–11), red on "world" (12–17),
//             speaker Ana, emotion joy
//   t2 4–6 s  "Second line"
//   t3 8–9 s  "Third 你好"
//   t4 10–12 s "Last one"          cue override Bebas · 120%
// `cueCount` replaces lane T's cues with that many 1 s cues (0.5 s apart).
//
// Rich subtitles ride `DOVO_AUTO_CAPTIONS` until S5 ships: [TranscriptRig.pump] turns it on
// through the test override (and [resetFlags] turns it back off).

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_data/files.dart';
import 'package:dovo_editor/src/app/editor_availability.dart' show EditorFlags;
import 'package:dovo_editor/src/app/editor_providers.dart';
import 'package:dovo_editor/src/editor/contracts/contracts.dart';
import 'package:dovo_editor/src/editor/editor_scope.dart';
import 'package:dovo_editor/src/editor/inspector/inspector_dock.dart';
import 'package:dovo_editor/src/editor/inspector/inspector_host.dart';
import 'package:dovo_editor/src/editor/layout/editor_layout.dart';
import 'package:dovo_editor/src/editor/panels/transcript/rich_cue_editor.dart';
import 'package:dovo_editor/src/editor/panels/transcript/transcript_view.dart';
import 'package:dovo_editor/src/editor/state/editor_controller.dart';
import 'package:dovo_editor/src/editor/state/editor_state.dart';
import 'package:dovo_editor/src/editor/state/playhead_controller.dart';
import 'package:dovo_editor/src/editor/state/transport_controller.dart';
import 'package:dovo_editor/src/editor/timeline/timeline_semantics.dart' show EditorAnnouncer;
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_render/plan.dart';
import 'package:dovo_render/testing.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../../inspector/inspector_rig.dart' show RegionFrame, RigTicker;
import '../../support/support.dart';

const int s = microsPerSecond;

/// The frame grid of the rig's project.
final FrameRate rate = FrameRate.fps30;

TimeUs frames(int n) => rate.timeOfFrame(n);

Finder key(Key k) => find.byKey(k);

/// Ids of the rig's project.
abstract final class Tr {
  static const TrackId main = TrackId('tr_main');
  static const TrackId t = TrackId('tr_t');
  static const TrackId empty = TrackId('tr_e');
  static const TrackId locked = TrackId('tr_l');

  static const ItemId t1 = ItemId('cu_t1');
  static const ItemId t2 = ItemId('cu_t2');
  static const ItemId t3 = ItemId('cu_t3');
  static const ItemId t4 = ItemId('cu_t4');
  static const ItemId l1 = ItemId('cu_l1');

  static const SpeakerId ana = SpeakerId('sp_ana');

  /// The id of the generated cue [i] (cueCount projects).
  static ItemId many(int i) => ItemId('cu_m$i');
}

/// Bold on "brave" of "Hello brave world".
const CueSpan braveBold = CueSpan(GraphemeRange(6, 11), CueStyleOverride(bold: true));

/// Red on "world" of "Hello brave world".
const CueSpan worldRed = CueSpan(GraphemeRange(12, 17), CueStyleOverride(color: 0xFFFF0000));

SubtitleCue cue(ItemId id, TimeUs start, TimeUs end, String text,
        {List<CueSpan> spans = const [], CueStyleOverride? override, SpeakerId? speaker, CueEmotion? emotion}) =>
    SubtitleCue(
      id: id,
      start: start,
      duration: end - start,
      text: text,
      spans: spans,
      styleOverride: override,
      speaker: speaker,
      emotion: emotion,
    );

MediaAsset _asset(String id) => MediaAsset(
      id: MediaId(id),
      kind: MediaKind.video,
      displayName: '$id.file',
      locator: AppRelativeLocator(AppRoot.support, 'dovo/editor/media/$id/file'),
      ownership: MediaOwnership.managedCopy,
      fingerprint: MediaFingerprint(sizeBytes: 1000, quickHash: id.padRight(40, '0')),
      probe: MediaProbe(kind: MediaKind.video, duration: 6000 * s, hasVideo: true, hasAudio: true, width: 1920, height: 1080),
      origin: MediaOrigin.files,
      addedAt: DateTime.utc(2026, 10, 1),
    );

/// The rig's project.
EditProject transcriptProject(ProjectId id, {int? cueCount}) {
  final cues = cueCount == null
      ? [
          cue(Tr.t1, 1 * s, 3 * s, 'Hello brave world',
              spans: const [braveBold, worldRed], speaker: Tr.ana, emotion: const CueEmotion(label: EmotionLabel.joy)),
          cue(Tr.t2, 4 * s, 6 * s, 'Second line'),
          cue(Tr.t3, 8 * s, 9 * s, 'Third 你好'),
          cue(Tr.t4, 10 * s, 12 * s, 'Last one', override: const CueStyleOverride(fontFamily: 'Bebas', sizeScale: 1.2)),
        ]
      : [for (var i = 0; i < cueCount; i++) cue(Tr.many(i), frames(45 * i), frames(45 * i + 30), 'Caption number $i of the long list')];
  final mainLength = cueCount == null ? 60 * s : frames(45 * cueCount + 30);
  return EditProject(
    id: id,
    meta: ProjectMeta(name: 'Transcript', createdAt: DateTime.utc(2026, 10, 1), updatedAt: DateTime.utc(2026, 10, 1)),
    timeline: Timeline(
      tracks: [
        Track(id: Tr.main, kind: TrackKind.video, isMain: true, items: [
          MediaClip(id: const ItemId('it_main'), start: 0, duration: mainLength, media: const MediaId('m_a'), visual: const VisualProps()),
        ]),
        Track(
          id: Tr.locked,
          kind: TrackKind.subtitle,
          name: 'Locked',
          locked: true,
          subtitle: const SubtitleTrackData(),
          items: [cue(Tr.l1, 0, 2 * s, 'Locked cue')],
        ),
        Track(id: Tr.empty, kind: TrackKind.subtitle, name: 'Empty', subtitle: const SubtitleTrackData()),
        Track(
          id: Tr.t,
          kind: TrackKind.subtitle,
          name: 'Transcript',
          subtitle: const SubtitleTrackData(speakers: [Speaker(id: Tr.ana, name: 'Ana')]),
          items: cues,
        ),
      ],
    ),
    pool: MediaPool({const MediaId('m_a'): _asset('m_a')}),
  );
}

/// Turns the rich-subtitles flag back off and clears announcements and toasts.
void resetFlags() {
  EditorFlags.debugAutoCaptionsOverride = null;
  EditorAnnouncer.instance.reset();
  DovoToast.dismiss();
}

/// The harness around the real inspector with a real, opened EditorController.
class TranscriptRig {
  TranscriptRig._(this.harness, this.id, this.tester, this.ticker);

  /// Harness.
  final EditorTestHarness harness;

  /// Project id.
  final ProjectId id;

  /// Tester.
  final WidgetTester tester;

  /// The playhead's ticker.
  final RigTicker ticker;

  /// The container of the pumped app.
  ProviderContainer get container => harness.containerOf(tester);

  /// The editor controller.
  EditorController get editor => container.read(editorControllerProvider(id).notifier);

  /// The editor state.
  EditorState get state => container.read(editorControllerProvider(id));

  /// The playhead.
  PlayheadController get playhead => container.read(playheadProvider(id));

  /// The transport.
  TransportController get transport => container.read(transportProvider(id));

  /// The working project.
  EditProject get project => state.project!;

  /// The history position (entries applied).
  int get entries => state.history.position;

  /// The cues of [t].
  List<SubtitleCue> cues(TrackId t) => [for (final i in project.tracks.firstWhere((x) => x.id == t).items) i as SubtitleCue];

  /// The cue [c], or null.
  SubtitleCue? cueOf(ItemId c) => project.index.locate(c)?.item as SubtitleCue?;

  /// The transcript view's state.
  TranscriptViewState get view => tester.state<TranscriptViewState>(find.byType(TranscriptView));

  /// The open rich editor's state.
  RichCueEditorState get richEditor => tester.state<RichCueEditorState>(find.byType(RichCueEditor));

  /// The transcript's scroll position.
  ScrollPosition get scroll => tester
      .state<ScrollableState>(find.descendant(of: key(TranscriptViewKeys.scroll), matching: find.byType(Scrollable)).first)
      .position;

  /// Pumps the panel host with rich subtitles on and opens [open] (the transcript of lane T).
  static Future<TranscriptRig> pump(
    WidgetTester tester, {
    EditorSurface surface = const EditorSurface(Size(1280, 900)),
    SubtitlesInspector? open = const SubtitlesInspector(track: Tr.t, section: SubtitlesPanelSection.transcript),
    int? cueCount,
    bool flag = true,
    List<Override> overrides = const [], // EXTENDED: AIS-26 (extra root overrides, e.g. the presets store)
  }) async {
    EditorFlags.debugAutoCaptionsOverride = flag;
    final repo = FakeProjectRepository();
    final empty = repo.seedEmpty('Transcript');
    final project = transcriptProject(empty.id, cueCount: cueCount);
    repo.seed(project);
    final ticker = RigTicker();
    final harness = EditorTestHarness(
      engine: FakeEditorEngine(validatePlans: false),
      repository: repo,
      overrides: [
        playheadProvider.overrideWith((ref, pid) => createPlayheadController(ref, pid, ticker: ticker, clock: () => Duration.zero)),
        ...overrides, // EXTENDED: AIS-26
      ],
    );
    final rig = TranscriptRig._(harness, project.id, tester, ticker);
    await harness.pumpApp(
      tester,
      EditorScope(
        projectId: project.id,
        child: const RegionFrame(
          inspectorOpen: true,
          regions: {EditorRegion.pane: InspectorHost()},
          dock: InspectorDock(),
        ),
      ),
      surface: surface,
    );
    await rig.real(() => rig.editor.open());
    if (open != null) await rig.openPanel(open);
    return rig;
  }

  /// Opens [route].
  Future<void> openPanel(SubtitlesInspector route) async {
    editor.openInspector(route);
    await tester.pump();
    await tester.pump();
  }

  /// Runs [body] with real async and pumps.
  Future<void> real(Future<void> Function() body) async {
    await tester.runAsync(() async {
      await body();
      for (var i = 0; i < 10; i++) {
        await Future<void>.delayed(Duration.zero);
      }
    });
    await tester.pump();
  }

  /// Seeks the playhead exactly to [t] and settles.
  Future<void> seek(TimeUs t) => real(() async {
        await playhead.seekExact(t);
      });

  /// Scrolls the row of [cue] fully into view (rows in the cache extent count as offstage).
  Future<void> showRow(ItemId cue) async {
    await tester.ensureVisible(find.byKey(TranscriptViewKeys.row(cue), skipOffstage: false));
    await tester.pump();
  }

  /// Opens the rich editor on [cue] (a tap on its text) and settles.
  Future<void> edit(ItemId cue) async {
    await showRow(cue);
    final rect = tester.getRect(key(TranscriptViewKeys.row(cue)));
    // Below the header line (the timestamp button), on the text.
    await tester.tapAt(Offset(rect.center.dx, rect.top + 44 + 10));
    await tester.pump();
    await tester.pump();
  }
}

/// Wraps a transcript test: the flag and announcements are reset whatever happens.
void testTranscript(String description, Future<void> Function(WidgetTester tester) body) => testWidgets(description, (tester) async {
      try {
        await body(tester);
        await tester.pump(const Duration(seconds: 5));
      } finally {
        resetFlags();
      }
    });

/// [testSurfaces] with the same wrapping.
void testTranscriptSurfaces(String description, Future<void> Function(WidgetTester tester, EditorSurface surface) body) =>
    testSurfaces(description, (tester, surface) async {
      try {
        await body(tester, surface);
        await tester.pump(const Duration(seconds: 5));
      } finally {
        resetFlags();
      }
    });
