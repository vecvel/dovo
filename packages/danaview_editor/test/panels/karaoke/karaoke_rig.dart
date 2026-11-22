// OWNER: AIS-20
//
// A rig for the karaoke and emoji tests: the editor harness with a real EditorController opened
// over FakeEditorEngine at 30 fps, and the captions panel placed in the inspector region by the
// real InspectorHost / InspectorDock (as AIS-17's transcript rig), so the track menu, the action
// registry and the sheets run as in the app.
//
// Lanes (bottom to top): the main video lane (one clip), the locked subtitle lane L (one cue with
// an emoji), the empty subtitle lane E and the topmost lane K:
//   k1 1–3 s   "Sing along now"   words recognised (timed)
//   k2 4–6 s   "Hello 😀 world"    words, one estimated; a typed emoji
//   k3 7–8 s   "🎉"                AI-added emoji only (removing it deletes the caption)
//   k4 9–11 s  "Great job 👍 🔥"   👍 AI-added (grapheme 10), 🔥 typed (12); no words
//   k5 12–14 s "No timings here"   no words
// So: 1 timed, 1 estimated, 3 without timings; 4 emojis, 2 added by AI, 1 caption only emoji.
//
// Rich subtitles ride `DANAVIEW_AUTO_CAPTIONS` until S5 ships: [KaraokeRig.pump] turns it on
// through the test override (and [resetKaraokeFlags] turns it back off).

import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/app/editor_availability.dart' show EditorFlags;
import 'package:danaview_editor/src/app/editor_providers.dart';
import 'package:danaview_editor/src/editor/contracts/contracts.dart';
import 'package:danaview_editor/src/editor/editor_scope.dart';
import 'package:danaview_editor/src/editor/inspector/inspector_dock.dart';
import 'package:danaview_editor/src/editor/inspector/inspector_host.dart';
import 'package:danaview_editor/src/editor/layout/editor_layout.dart';
import 'package:danaview_editor/src/editor/panels/subtitles_panel.dart';
import 'package:danaview_editor/src/editor/state/editor_controller.dart';
import 'package:danaview_editor/src/editor/state/editor_state.dart';
import 'package:danaview_editor/src/editor/state/playhead_controller.dart';
import 'package:danaview_editor/src/editor/state/transport_controller.dart';
import 'package:danaview_editor/src/editor/timeline/timeline_semantics.dart' show EditorAnnouncer;
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_engine_api/testing.dart';
import 'package:danaview_ui_kit/danaview_ui_kit.dart';

import '../../inspector/inspector_rig.dart' show RegionFrame, RigTicker;
import '../../support/support.dart';

const int s = microsPerSecond;

Finder key(Key k) => find.byKey(k);

/// Ids of the rig's project.
abstract final class Kr {
  static const TrackId main = TrackId('tr_main');
  static const TrackId k = TrackId('tr_k');
  static const TrackId empty = TrackId('tr_e');
  static const TrackId locked = TrackId('tr_l');

  static const ItemId k1 = ItemId('cu_k1');
  static const ItemId k2 = ItemId('cu_k2');
  static const ItemId k3 = ItemId('cu_k3');
  static const ItemId k4 = ItemId('cu_k4');
  static const ItemId k5 = ItemId('cu_k5');
  static const ItemId l1 = ItemId('cu_l1');
}

/// Words of "Sing along now" (recognised).
const List<CueWord> singWords = [
  CueWord(GraphemeRange(0, 4), 0, 500000),
  CueWord(GraphemeRange(5, 10), 600000, 1200000),
  CueWord(GraphemeRange(11, 14), 1300000, 1900000),
];

/// Words of "Hello 😀 world" (the second one estimated).
const List<CueWord> helloWords = [
  CueWord(GraphemeRange(0, 5), 0, 600000),
  CueWord(GraphemeRange(8, 13), 900000, 1800000, estimated: true),
];

SubtitleCue kCue(ItemId id, TimeUs start, TimeUs end, String text, {List<CueWord> words = const [], List<GraphemeRange> marks = const []}) =>
    SubtitleCue(id: id, start: start, duration: end - start, text: text, words: words, emojiMarks: marks);

/// The cues of lane K.
List<SubtitleCue> karaokeCues() => [
      kCue(Kr.k1, 1 * s, 3 * s, 'Sing along now', words: singWords),
      kCue(Kr.k2, 4 * s, 6 * s, 'Hello 😀 world', words: helloWords),
      kCue(Kr.k3, 7 * s, 8 * s, '🎉', marks: const [GraphemeRange(0, 1)]),
      kCue(Kr.k4, 9 * s, 11 * s, 'Great job 👍 🔥', marks: const [GraphemeRange(10, 11)]),
      kCue(Kr.k5, 12 * s, 14 * s, 'No timings here'),
    ];

/// Lane K of the rig's project, standalone (pure tests).
Track karaokeLane({SubtitleTrackData data = const SubtitleTrackData(), List<SubtitleCue>? cues}) =>
    Track(id: Kr.k, kind: TrackKind.subtitle, name: 'Karaoke', subtitle: data, items: cues ?? karaokeCues());

MediaAsset _asset(String id) => MediaAsset(
      id: MediaId(id),
      kind: MediaKind.video,
      displayName: '$id.file',
      locator: AppRelativeLocator(AppRoot.support, 'danaview/editor/media/$id/file'),
      ownership: MediaOwnership.managedCopy,
      fingerprint: MediaFingerprint(sizeBytes: 1000, quickHash: id.padRight(40, '0')),
      probe: MediaProbe(kind: MediaKind.video, duration: 600 * s, hasVideo: true, hasAudio: true, width: 1920, height: 1080),
      origin: MediaOrigin.files,
      addedAt: DateTime.utc(2026, 11, 1),
    );

/// The rig's project.
EditProject karaokeProject(ProjectId id, {SubtitleTrackData data = const SubtitleTrackData()}) => EditProject(
      id: id,
      meta: ProjectMeta(name: 'Karaoke', createdAt: DateTime.utc(2026, 11, 1), updatedAt: DateTime.utc(2026, 11, 1)),
      timeline: Timeline(
        tracks: [
          Track(id: Kr.main, kind: TrackKind.video, isMain: true, items: [
            MediaClip(id: const ItemId('it_main'), start: 0, duration: 60 * s, media: const MediaId('m_a'), visual: const VisualProps()),
          ]),
          Track(
            id: Kr.locked,
            kind: TrackKind.subtitle,
            name: 'Locked',
            locked: true,
            subtitle: const SubtitleTrackData(),
            items: [kCue(Kr.l1, 0, 2 * s, 'Locked 😀')],
          ),
          Track(id: Kr.empty, kind: TrackKind.subtitle, name: 'Empty', subtitle: const SubtitleTrackData()),
          karaokeLane(data: data),
        ],
      ),
      pool: MediaPool({const MediaId('m_a'): _asset('m_a')}),
    );

/// Turns the rich-subtitles flag back off and clears announcements and toasts.
void resetKaraokeFlags() {
  EditorFlags.debugAutoCaptionsOverride = null;
  EditorAnnouncer.instance.reset();
  DanaviewToast.dismiss();
}

/// The harness around the real inspector with a real, opened EditorController.
class KaraokeRig {
  KaraokeRig._(this.harness, this.id, this.tester);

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

  /// The transport.
  TransportController get transport => container.read(transportProvider(id));

  /// The working project.
  EditProject get project => state.project!;

  /// The history position (entries applied).
  int get entries => state.history.position;

  /// Lane [t].
  Track lane(TrackId t) => project.tracks.firstWhere((x) => x.id == t);

  /// The data of lane [t].
  SubtitleTrackData data(TrackId t) => lane(t).subtitle!;

  /// The cue [c], or null.
  SubtitleCue? cueOf(ItemId c) => project.index.locate(c)?.item as SubtitleCue?;

  /// Pumps the panel host with rich subtitles on (unless [flag] is false) and opens [open] (the
  /// captions panel of lane K). [data] is lane K's track data.
  static Future<KaraokeRig> pump(
    WidgetTester tester, {
    EditorSurface surface = const EditorSurface(Size(1280, 900)),
    SubtitlesInspector? open = const SubtitlesInspector(track: Kr.k),
    SubtitleTrackData data = const SubtitleTrackData(),
    bool flag = true,
  }) async {
    EditorFlags.debugAutoCaptionsOverride = flag;
    final repo = FakeProjectRepository();
    final empty = repo.seedEmpty('Karaoke');
    final project = karaokeProject(empty.id, data: data);
    repo.seed(project);
    final ticker = RigTicker();
    final harness = EditorTestHarness(
      engine: FakeEditorEngine(validatePlans: false),
      repository: repo,
      overrides: [
        playheadProvider.overrideWith((ref, pid) => createPlayheadController(ref, pid, ticker: ticker, clock: () => Duration.zero)),
      ],
    );
    final rig = KaraokeRig._(harness, project.id, tester);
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

  /// Settles the sheet's route animation.
  Future<void> settle() async {
    for (var i = 0; i < 6; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  /// Opens the captions panel's track menu.
  Future<void> openMenu() async {
    await tester.tap(key(SubtitlesPanelKeys.menu));
    await settle();
  }

  /// Taps the track menu row labelled [label] and settles the sheet it opens.
  Future<void> menuRow(String label) async {
    await openMenu();
    final row = find.text(label);
    await tester.ensureVisible(row);
    await tester.pump();
    await tester.tap(row);
    await settle();
  }

  /// Taps [k] after scrolling it into view.
  Future<void> tapKey(Key k) async {
    await tester.ensureVisible(find.byKey(k));
    await tester.pump();
    await tester.tap(find.byKey(k));
    await tester.pump();
    await tester.pump();
  }

  /// Closes the topmost sheet.
  Future<void> closeSheet() async {
    Navigator.of(tester.element(find.byType(SubtitlesPanel)), rootNavigator: false).pop();
    await settle();
  }
}

/// Wraps a karaoke test: the flag and announcements are reset whatever happens.
void testKaraoke(String description, Future<void> Function(WidgetTester tester) body) => testWidgets(description, (tester) async {
      try {
        await body(tester);
        await tester.pump(const Duration(seconds: 5));
      } finally {
        resetKaraokeFlags();
      }
    });

/// [testSurfaces] with the same wrapping.
void testKaraokeSurfaces(String description, Future<void> Function(WidgetTester tester, EditorSurface surface) body) =>
    testSurfaces(description, (tester, surface) async {
      try {
        await body(tester, surface);
        await tester.pump(const Duration(seconds: 5));
      } finally {
        resetKaraokeFlags();
      }
    });
