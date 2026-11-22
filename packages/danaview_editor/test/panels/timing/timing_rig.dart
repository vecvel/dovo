// OWNER: AIS-19
//
// A rig for the timing tools: the editor harness with a real EditorController opened over
// FakeEditorEngine at 30 fps, with [TimingTools] for one cue in a scroll view, a ticker-driven
// playhead and an overridable speech energy source.
//
// Lanes (bottom to top): the main video lane (one clip with audio), the locked lane L (one cue) and
// lane T:
//   a 1–3 s   "Hello brave world"  recognised words 1.2–1.5, 1.6–2.0, 2.1–2.6 s
//   b 4–6 s   "Second line"        no words
//   c 6–8 s   "Third line"         touches b
//   d 10–11 s "Last"               estimated word over the whole cue

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/app/editor_availability.dart' show EditorFlags;
import 'package:danaview_editor/src/app/editor_providers.dart';
import 'package:danaview_editor/src/editor/actions/editor_action_registry.dart' show WidgetActionContext;
import 'package:danaview_editor/src/editor/editor_scope.dart';
import 'package:danaview_editor/src/editor/panels/transcript/timing_tools.dart';
import 'package:danaview_editor/src/editor/state/editor_controller.dart';
import 'package:danaview_editor/src/editor/state/editor_state.dart';
import 'package:danaview_editor/src/editor/state/playhead_controller.dart';
import 'package:danaview_editor/src/editor/timeline/timeline_semantics.dart' show EditorAnnouncer;
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart' show EnergyEnvelope;
import 'package:danaview_editor_engine_api/testing.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../inspector/inspector_rig.dart' show RigTicker;
import '../../support/support.dart';

const int s = microsPerSecond;
const int ms = 1000;

/// The rig's frame grid.
final FrameRate rate = FrameRate.fps30;

TimeUs frames(int n) => rate.timeOfFrame(n);

Finder key(Key k) => find.byKey(k);

/// Ids of the rig's project.
abstract final class Tm {
  static const TrackId main = TrackId('tr_main');
  static const TrackId t = TrackId('tr_t');
  static const TrackId locked = TrackId('tr_l');

  static const ItemId a = ItemId('cu_a');
  static const ItemId b = ItemId('cu_b');
  static const ItemId c = ItemId('cu_c');
  static const ItemId d = ItemId('cu_d');
  static const ItemId l1 = ItemId('cu_l1');
}

CueWord word(int g0, int g1, int startMs, int endMs, {bool est = false}) =>
    CueWord(GraphemeRange(g0, g1), startMs * ms, endMs * ms, estimated: est);

SubtitleCue tcue(ItemId id, TimeUs start, TimeUs end, String text, [List<CueWord> words = const []]) =>
    SubtitleCue(id: id, start: start, duration: end - start, text: text, words: words);

MediaAsset _asset(String id) => MediaAsset(
      id: MediaId(id),
      kind: MediaKind.video,
      displayName: '$id.file',
      locator: AppRelativeLocator(AppRoot.support, 'danaview/editor/media/$id/file'),
      ownership: MediaOwnership.managedCopy,
      fingerprint: MediaFingerprint(sizeBytes: 1000, quickHash: id.padRight(40, '0')),
      probe: MediaProbe(kind: MediaKind.video, duration: 6000 * s, hasVideo: true, hasAudio: true, width: 1920, height: 1080),
      origin: MediaOrigin.files,
      addedAt: DateTime.utc(2026, 11, 1),
    );

/// The rig's project.
EditProject timingProject(ProjectId id) => EditProject(
      id: id,
      meta: ProjectMeta(name: 'Timing', createdAt: DateTime.utc(2026, 11, 1), updatedAt: DateTime.utc(2026, 11, 1)),
      timeline: Timeline(
        tracks: [
          Track(id: Tm.main, kind: TrackKind.video, isMain: true, items: [
            MediaClip(id: const ItemId('it_main'), start: 0, duration: 60 * s, media: const MediaId('m_a'), visual: const VisualProps()),
          ]),
          Track(
            id: Tm.locked,
            kind: TrackKind.subtitle,
            name: 'Locked',
            locked: true,
            subtitle: const SubtitleTrackData(),
            items: [
              tcue(Tm.l1, 0, 2 * s, 'Locked cue', [word(0, 6, 300, 600)])
            ],
          ),
          Track(
            id: Tm.t,
            kind: TrackKind.subtitle,
            name: 'Captions',
            subtitle: const SubtitleTrackData(),
            items: [
              tcue(Tm.a, 1 * s, 3 * s, 'Hello brave world', [word(0, 5, 200, 500), word(6, 11, 600, 1000), word(12, 17, 1100, 1600)]),
              tcue(Tm.b, 4 * s, 6 * s, 'Second line'),
              tcue(Tm.c, 6 * s, 8 * s, 'Third line'),
              tcue(Tm.d, 10 * s, 11 * s, 'Last', [word(0, 4, 0, 1000, est: true)]),
            ],
          ),
        ],
      ),
      pool: MediaPool({const MediaId('m_a'): _asset('m_a')}),
    );

/// Silence with speech over [spans] (ms of timeline time), 10 ms hops from 0.
EnergyEnvelope speechOver(List<(int, int)> spans, {int lengthMs = 20000}) => EnergyEnvelope(
      start: 0,
      hop: 10 * ms,
      values: [for (var i = 0; i < lengthMs ~/ 10; i++) spans.any((r) => i * 10 >= r.$1 && i * 10 < r.$2) ? 0.5 : 0.002],
    );

/// Turns the rich-subtitles flag back off and clears announcements and toasts.
void resetTimingFlags() {
  EditorFlags.debugAutoCaptionsOverride = null;
  EditorAnnouncer.instance.reset();
  DanaviewToast.dismiss();
}

/// The harness around [TimingTools] with a real, opened EditorController.
class TimingRig {
  TimingRig._(this.harness, this.id, this.tester);

  /// Harness.
  final EditorTestHarness harness;

  /// Project id.
  final ProjectId id;

  /// Tester.
  final WidgetTester tester;

  /// The container of the pumped app.
  ProviderContainer get container => harness.containerOf(tester);

  /// The editor controller.
  EditorController get editor => container.read(editorControllerProvider(id).notifier);

  /// The editor state.
  EditorState get state => container.read(editorControllerProvider(id));

  /// The playhead.
  PlayheadController get playhead => container.read(playheadProvider(id));

  /// The working project.
  EditProject get project => state.project!;

  /// The history position (entries applied).
  int get entries => state.history.position;

  /// The cues of [t].
  List<SubtitleCue> cues([TrackId t = Tm.t]) => [for (final i in project.tracks.firstWhere((x) => x.id == t).items) i as SubtitleCue];

  /// The cue [c], or null.
  SubtitleCue? cueOf(ItemId c) => project.index.locate(c)?.item as SubtitleCue?;

  /// An action context for the registry.
  WidgetActionContext get actionContext =>
      WidgetActionContext.container(projectId: id, context: tester.element(find.byType(TimingTools)), container: container);

  /// Pumps [TimingTools] for [cue] on [track] with rich subtitles on ([flag]) and [energy] as the
  /// speech energy (none by default).
  static Future<TimingRig> pump(
    WidgetTester tester, {
    EditorSurface surface = const EditorSurface(Size(1280, 900)),
    ItemId cue = Tm.a,
    TrackId track = Tm.t,
    EnergyEnvelope? energy,
    bool flag = true,
  }) async {
    EditorFlags.debugAutoCaptionsOverride = flag;
    final repo = FakeProjectRepository();
    final empty = repo.seedEmpty('Timing');
    final project = timingProject(empty.id);
    repo.seed(project);
    final ticker = RigTicker();
    final harness = EditorTestHarness(
      engine: FakeEditorEngine(validatePlans: false),
      repository: repo,
      overrides: [
        playheadProvider.overrideWith((ref, pid) => createPlayheadController(ref, pid, ticker: ticker, clock: () => Duration.zero)),
        speechEnergyProvider.overrideWith((ref, pid) => (p, window) => energy),
      ],
    );
    final rig = TimingRig._(harness, project.id, tester);
    await harness.pumpApp(
      tester,
      EditorScope(
        projectId: project.id,
        child: Align(
          alignment: Alignment.topLeft,
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(DanaviewSpacing.lg),
            child: TimingTools(track: track, cue: cue),
          ),
        ),
      ),
      surface: surface,
    );
    await rig.real(() => rig.editor.open());
    await tester.pump();
    return rig;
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

  /// Taps [k] and pumps.
  Future<void> tap(Key k) async {
    await tester.ensureVisible(find.byKey(k));
    await tester.tap(find.byKey(k));
    await tester.pump();
  }
}

/// Wraps a timing test: the flag and announcements are reset whatever happens.
void testTiming(String description, Future<void> Function(WidgetTester tester) body) => testWidgets(description, (tester) async {
      try {
        await body(tester);
        await tester.pump(const Duration(seconds: 5));
      } finally {
        resetTimingFlags();
      }
    });

/// [testSurfaces] with the same wrapping.
void testTimingSurfaces(String description, Future<void> Function(WidgetTester tester, EditorSurface surface) body) =>
    testSurfaces(description, (tester, surface) async {
      try {
        await body(tester, surface);
        await tester.pump(const Duration(seconds: 5));
      } finally {
        resetTimingFlags();
      }
    });
