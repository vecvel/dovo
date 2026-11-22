// OWNER: AIS-16
//
// Preview overlay v2 (AI_STUDIO_PLAN AIS-16, D-68, §3.4):
// * parity: rich runs, karaoke at word boundaries (progressive and fill), RTL (plain and karaoke)
//   and a per-cue placement match the AIS-13 sprites placed as the export places them, within
//   1 px, plus goldens of the overlay;
// * scene: per-cue placement through `cueAnchorOf`, karaoke reveal = floor(karaokeRevealAt) with
//   memoized keys, highlight layouts with the base metrics, karaoke off paints no highlight;
// * ghost project: the overlay paints it, nothing else sees it (no state change, no engine call);
// * per-frame cost ≤ 1 ms for 10 visible items including two karaoke cues (4× that without
//   DV_PERF_STRICT=1, as UX-19);
// * playback with a karaoke cue repaints the overlay per frame and never rebuilds the scaffold.

import 'dart:io' show Platform;
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/debug/rebuild_counters.dart';
import 'package:danaview_editor/src/editor/layout/editor_scaffold.dart';
import 'package:danaview_editor/src/editor/preview/canvas_geometry.dart';
import 'package:danaview_editor/src/editor/preview/text_overlay_layer.dart';
import 'package:danaview_editor_core/eval.dart';
import 'package:danaview_editor_core/model.dart';
import 'package:danaview_editor_core/ops.dart';
import 'package:danaview_editor_engine_api/danaview_editor_engine_api.dart';

import '../../support/support.dart' show FakeProjectRepository;
import '../surface/preview_rig.dart' show PreviewRig, previewProject;
import 'rich_overlay_support.dart';

final bool _perfStrict = Platform.environment['DV_PERF_STRICT'] == '1';
const int _looseFactor = 4;
String get _perfMode => _perfStrict ? 'DV_PERF_STRICT=1' : 'loose ×$_looseFactor, no DV_PERF_STRICT';

const CueStyleOverride _highlight = CueStyleOverride(color: 0xFFFFD400, highlight: Opt.value(0x99202020));

/// Words of "Sing along today" (cue-local µs).
const List<CueWord> _singWords = [
  CueWord(GraphemeRange(0, 4), 0, 600000),
  CueWord(GraphemeRange(5, 10), 900000, 1700000),
  CueWord(GraphemeRange(11, 16), 2000000, 3200000),
];

/// Words of the Arabic line "مرحبا بالعالم" (5 + space + 7 clusters).
const List<CueWord> _arabicWords = [
  CueWord(GraphemeRange(0, 5), 0, 1000000),
  CueWord(GraphemeRange(6, 13), 1500000, 3000000),
];

const String _arabic = 'مرحبا بالعالم';

List<EditCommand> _karaoke(CueIds ids, List<CueWord> words, {KaraokeMode mode = KaraokeMode.progressive}) => [
      SetSubtitleStyle(ids.track, const SubtitleStyle(background: null, outline: StrokeStyle(widthPt: 3))),
      SetSubtitlePosition(ids.track, const CustomSubtitlePosition(0.75)),
      SetSubtitleKaraoke(ids.track, KaraokeSettings(mode: mode, highlight: _highlight)),
      if (words.isNotEmpty) SetCueWords(ids.cue, words),
    ];

/// A parity case: a cue and the times to compare. Vertical positions are custom Y, which places
/// a block by its centre whatever its size (see the summary of AIS-16 for top/bottom anchoring).
class _Case {
  const _Case(this.name, this.text, this.extra, this.times);

  final String name;
  final String text;
  final List<EditCommand> Function(CueIds ids) extra;
  final List<TimeUs> times;
}

final List<_Case> _cases = [
  _Case(
    'rich',
    'Bold red big serif marked',
    (ids) => [
      SetSubtitlePosition(ids.track, const CustomSubtitlePosition(0.7)),
      SetSubtitleStyle(ids.track, const SubtitleStyle(outline: StrokeStyle(widthPt: 2))),
      ApplyCueStyle({ids.cue}, const CueStyleOverride(bold: true), range: const GraphemeRange(0, 4)),
      ApplyCueStyle({ids.cue}, const CueStyleOverride(color: 0xFFE53935), range: const GraphemeRange(5, 8)),
      ApplyCueStyle({ids.cue}, const CueStyleOverride(sizeScale: 1.5, underline: true), range: const GraphemeRange(9, 12)),
      ApplyCueStyle({ids.cue}, const CueStyleOverride(fontFamily: 'playfair', italic: true), range: const GraphemeRange(13, 18)),
      ApplyCueStyle(
        {ids.cue},
        const CueStyleOverride(
          highlight: Opt.value(0xCC1E3A8A),
          outline: Opt.value(StrokeStyle(color: 0xFF00897B, widthPt: 3)),
          shadow: Opt.value(ShadowStyle(opacity: 0.7, blurPt: 4, distancePt: 4)),
          strike: true,
        ),
        range: const GraphemeRange(19, 25),
      ),
    ],
    const [1 * us],
  ),
  _Case(
    'karaoke_progressive',
    'Sing along today',
    (ids) => _karaoke(ids, _singWords),
    // Before the first word ends, exactly at each word start and 1 µs before the second word.
    const [300000, 899999, 900000, 2000000, 3500000],
  ),
  _Case('karaoke_fill', 'Sing along today', (ids) => _karaoke(ids, _singWords, mode: KaraokeMode.fill), const [1300000, 2600000]),
  _Case(
    'rtl',
    _arabic,
    (ids) => [
      SetSubtitlePosition(ids.track, const CustomSubtitlePosition(0.6)),
      SetSubtitleDirection(ids.track, SubtitleDirection.rtl),
    ],
    const [1 * us],
  ),
  _Case(
    'rtl_karaoke',
    _arabic,
    (ids) => [..._karaoke(ids, _arabicWords), SetSubtitleDirection(ids.track, SubtitleDirection.rtl)],
    const [500000, 1500000],
  ),
  _Case(
    'placed',
    'Placed on the left\nsecond line',
    (ids) => [
      SetCuePlacement({ids.cue}, const CuePlacement(vertical: CustomSubtitlePosition(0.3), x: 0.3, align: TextAlignH.left)),
    ],
    const [1 * us],
  ),
];

Future<ui.Image> _overlay(TextOverlayScene scene, EditProject project, TimeUs t, {double scale = 1}) =>
    overlayImage(scene, project, t, scale: scale);

bool _yellow(int r, int g, int b, int a) => a > 200 && r > 200 && g > 170 && b < 90;

/// Bounds of the highlight-coloured pixels of a 1920-wide RGBA buffer, or null.
ui.Rect? _yellowBounds(List<int> rgba, {int w = 1920}) {
  var x0 = 1 << 30, y0 = 1 << 30, x1 = -1, y1 = -1;
  for (var i = 0; i < rgba.length; i += 4) {
    if (!_yellow(rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3])) continue;
    final x = (i ~/ 4) % w, y = (i ~/ 4) ~/ w;
    if (x < x0) x0 = x;
    if (y < y0) y0 = y;
    if (x > x1) x1 = x;
    if (y > y1) y1 = y;
  }
  return x1 < 0 ? null : ui.Rect.fromLTRB(x0.toDouble(), y0.toDouble(), x1 + 1.0, y1 + 1.0);
}

int _count(List<int> rgba, bool Function(int r, int g, int b, int a) test) {
  var n = 0;
  for (var i = 0; i < rgba.length; i += 4) {
    if (test(rgba[i], rgba[i + 1], rgba[i + 2], rgba[i + 3])) n++;
  }
  return n;
}

void main() {
  setUpAll(loadRichOverlayFonts);

  group('parity with the AIS-13 sprites (within 1 px)', () {
    for (final c in _cases) {
      for (final t in c.times) {
        test('${c.name} at ${t / us}s', () async {
          final (project, ids) = cueProject(c.text, extra: c.extra);
          final rasterizer = TextSpriteRasterizer(engine: richOverlayEngine());
          final scene = TextOverlayScene(rasterizer.engine);
          final image = await _overlay(scene, project, t);
          final a = await rgbaOf(image);
          final w = image.width, h = image.height;
          image.dispose();
          final b = await exportLikeCueRgba(rasterizer, project, ids.cue, t);
          expectWithin1px(a, b, w, h, reason: c.name);
          final (cue, data) = cueOf(project, ids.cue);
          if (data.karaoke.isOn) {
            // The highlight colour covers the same glyphs in both: the lit region's bounds agree
            // within 2 px (the sprite is resampled at a half-pixel offset, which also thins its
            // fully opaque yellow core, so counts only agree roughly).
            final ya = _count(a, _yellow), yb = _count(b, _yellow);
            final ra = _yellowBounds(a), rb = _yellowBounds(b);
            expect(ra == null, rb == null, reason: 'highlight $ra vs $rb');
            if (ra != null && rb != null) {
              for (final (p, q) in [(ra.left, rb.left), (ra.top, rb.top), (ra.right, rb.right), (ra.bottom, rb.bottom)]) {
                expect((p - q).abs(), lessThanOrEqualTo(2), reason: 'highlight $ra vs $rb');
              }
            }
            expect((ya - yb).abs(), lessThanOrEqualTo(yb * 0.3 + 30), reason: 'highlight px $ya vs $yb');
            final n = karaokeRevealAt(cue, data, t - cue.start)!;
            if (n.floor() <= cuePrefixClusters(cue, data)) expect(ya, 0, reason: 'nothing revealed yet');
            if (n.floor() > 0) expect(ya, greaterThan(0), reason: '${n.floor()} clusters revealed');
          }
        });
      }
    }

    test('negative control: a highlight one word ahead is detected', () async {
      final (project, ids) = cueProject('Sing along today', extra: (ids) => _karaoke(ids, _singWords));
      final rasterizer = TextSpriteRasterizer(engine: richOverlayEngine());
      final image = await _overlay(TextOverlayScene(rasterizer.engine), project, 900000);
      final a = await rgbaOf(image);
      image.dispose();
      final b = await exportLikeCueRgba(rasterizer, project, ids.cue, 899999);
      expect((_yellowBounds(a)!.right - _yellowBounds(b)!.right).abs(), greaterThan(50));
    });

    test('karaoke reveals word by word: highlight pixels grow at each word start', () async {
      final (project, _) = cueProject('Sing along today', extra: (ids) => _karaoke(ids, _singWords));
      final scene = TextOverlayScene(richOverlayEngine());
      final counts = <int>[];
      for (final t in const [0, 899999, 900000, 1999999, 2000000]) {
        final image = await _overlay(scene, project, t);
        counts.add(_count(await rgbaOf(image), _yellow));
        image.dispose();
      }
      expect(counts[0], greaterThan(0), reason: 'progressive: the first word is lit at its start');
      expect(counts[1], counts[0], reason: 'no change inside a word');
      expect(counts[2], greaterThan(counts[1]));
      expect(counts[3], counts[2]);
      expect(counts[4], greaterThan(counts[3]));
    });
  });

  group('goldens', () {
    for (final c in _cases) {
      test('overlay ${c.name}', () async {
        final (project, _) = cueProject(c.text, extra: c.extra);
        final scene = TextOverlayScene(richOverlayEngine());
        final image = await _overlay(scene, project, c.times.last, scale: 0.5);
        await expectLater(image, matchesGoldenFile('goldens/rich_overlay_${c.name}.png'));
        image.dispose();
      });
    }
  });

  group('scene', () {
    test('per-cue placement: centre from cueAnchorOf (top safe position, x, alignment)', () {
      final (project, ids) = cueProject('Placed', extra: (ids) => [
            SetCuePlacement({ids.cue}, const CuePlacement(vertical: SubtitlePosition.top, x: 0.25)),
          ]);
      final e = TextOverlayScene(TextLayoutEngine()).entriesAt(project, 1 * us).single;
      final b = e.layout.blockSize;
      final (cue, data) = cueOf(project, ids.cue);
      expect(e.center, cueAnchorOf(cue, data, Size2(b.width, b.height), const Size2(1920, 1080)).center);
      expect(e.center.dy - b.height / 2, moreOrLessEquals(subtitleSafeMargin * 1080, epsilon: 1e-9), reason: 'block top on the safe line');
      expect(e.center.dx, moreOrLessEquals(0.25 * 1920, epsilon: 1e-9));
    });

    test('a cue without placement keeps v1 placement (track position)', () {
      final (project, _) = cueProject('Default');
      final e = TextOverlayScene(TextLayoutEngine()).entriesAt(project, 0).single;
      final b = e.layout.blockSize;
      expect(e.center.dx, 960);
      expect(e.center.dy + b.height / 2, moreOrLessEquals(1080 - subtitleSafeMargin * 1080, epsilon: 0.01));
      expect(e.highlight, isNull);
    });

    test('karaoke: reveal = floor(karaokeRevealAt), memoized keys, highlight with base metrics', () {
      final (project, ids) = cueProject('Sing along today', extra: (ids) => _karaoke(ids, _singWords, mode: KaraokeMode.fill));
      final scene = TextOverlayScene(TextLayoutEngine());
      final (cue, data) = cueOf(project, ids.cue);
      for (var t = 0; t < 4 * us; t += 33333) {
        final e = scene.entriesAt(project, t).single;
        expect(e.highlight, isNotNull);
        expect(e.highlightReveal, karaokeRevealAt(cue, data, t - cue.start)!.floor(), reason: 't=$t');
        expect(e.highlight!.blockSize, e.layout.blockSize);
      }
      expect(identical(scene.karaokeKeysOf(cue, data), scene.karaokeKeysOf(cue, data)), isTrue);
      expect(scene.karaokeKeysOf(cue, data), karaokeRevealKeys(cue, data));
      final e0 = scene.entriesAt(project, 0).single;
      expect(identical(scene.entriesAt(project, 1 * us).single.highlight, e0.highlight), isTrue, reason: 'layouts memoized');
    });

    test('a cue without words uses estimated timings', () {
      final (project, ids) = cueProject('Sing along today', extra: (ids) => _karaoke(ids, const []));
      final scene = TextOverlayScene(TextLayoutEngine());
      final (cue, data) = cueOf(project, ids.cue);
      expect(cue.words, isEmpty);
      final reveals = [for (var t = 0; t < 4 * us; t += 100000) scene.entriesAt(project, t).single.highlightReveal];
      expect(reveals.first, greaterThan(0));
      expect(reveals.last, 16);
      expect(reveals, orderedEquals([...reveals]..sort()), reason: 'non-decreasing');
      expect(scene.karaokeRevealOf(cue, data, 2 * us), karaokeRevealAt(cue, data, 2 * us)!.floor());
    });

    test('rich runs: the overlay lays out the AIS-12 spec of the cue', () {
      final (project, ids) = cueProject('Bold and plain', extra: (ids) => [
            ApplyCueStyle({ids.cue}, const CueStyleOverride(bold: true), range: const GraphemeRange(0, 4)),
          ]);
      final e = TextOverlayScene(TextLayoutEngine()).entriesAt(project, 0).single;
      final (cue, data) = cueOf(project, ids.cue);
      expect(e.layout.spec, cueLayoutSpecOf(cue, data, project.settings.canvas));
      expect(e.layout.spec.runs.length, greaterThan(1));
    });
  });

  group('performance', () {
    test('per-frame cost ≤ 1 ms for 10 visible items including two karaoke cues', () {
      final (project, _) = cueProject('Sing along today', before: [
        for (var i = 0; i < 8; i++) AddText(0, text: 'Item $i with a longer line', duration: 4 * us),
      ], extra: (ids) => [
        ..._karaoke(ids, _singWords),
        // A second karaoke lane (fill) with its own cue.
        const AddTrack(TrackKind.subtitle),
      ]);
      final second = project.tracks.lastWhere((t) => t.kind == TrackKind.subtitle && t.items.isEmpty).id;
      final edit = EditSession(project, ids: SeededIdGenerator(99));
      final added = edit.apply(AddCue(0, 'And a second karaoke line', duration: 4 * us, track: second));
      expect(added.changed, isTrue, reason: '$added');
      expect(edit.apply(SetSubtitleKaraoke(second, const KaraokeSettings(mode: KaraokeMode.fill, highlight: _highlight))).changed, isTrue);
      expect(edit.apply(SetSubtitlePosition(second, SubtitlePosition.top)).changed, isTrue);
      final p = edit.committedProject;
      final scene = TextOverlayScene(TextLayoutEngine());
      final at0 = scene.entriesAt(p, 0);
      expect(at0, hasLength(10));
      expect(at0.where((e) => e.highlight != null), hasLength(2));
      final playhead = ValueNotifier<TimeUs>(0);
      final geometry = CanvasGeometry.letterbox(const Size(1920, 1080), const Size(390, 219.375));
      final painter = TextOverlayPainter(scene: scene, project: p, playhead: playhead, geometry: geometry);
      void frame(int k) {
        playhead.value = k * 33333;
        final rec = ui.PictureRecorder();
        painter.paint(ui.Canvas(rec), const Size(390, 219.375));
        rec.endRecording().dispose();
      }

      for (var k = 0; k < 30; k++) {
        frame(k);
      }
      const frames = 300;
      final sw = Stopwatch()..start();
      for (var k = 0; k < frames; k++) {
        frame(k % 100);
      }
      sw.stop();
      final perFrameMs = sw.elapsedMicroseconds / frames / 1000;
      expect(perFrameMs, lessThanOrEqualTo(_perfStrict ? 1.0 : 1.0 * _looseFactor),
          reason: 'per frame: ${perFrameMs.toStringAsFixed(3)} ms ($_perfMode)');
      debugPrint('rich overlay: ${perFrameMs.toStringAsFixed(3)} ms per frame for 10 items with 2 karaoke cues');
    });
  });

  group('in the editor', () {
    setUp(() => EditorRebuildCounters.reset());

    EditProject karaokeProject(FakeProjectRepository repo) {
      final base = previewProject(repo, extra: const [AddCue(0, 'Sing along today', duration: 4 * us)]);
      final track = base.tracks.firstWhere((t) => t.kind == TrackKind.subtitle);
      final edit = EditSession(base);
      for (final c in _karaoke((track: track.id, cue: track.items.single.id), _singWords)) {
        final out = edit.apply(c);
        if (!out.changed) throw StateError('$c -> $out');
      }
      final project = edit.committedProject;
      repo.seed(project);
      return project;
    }

    testWidgets('playback with a karaoke cue repaints the overlay per frame and never rebuilds the scaffold', (tester) async {
      final rig = await PreviewRig.pump(
        tester,
        project: karaokeProject,
        home: (id) => EditorScaffold(inspectorOpen: false, topBar: (context, transport) => const SizedBox.expand()),
      );
      expect(find.byType(TextOverlayLayer), findsOneWidget);
      await rig.real(() => rig.transport.play());
      final counts = await EditorRebuildCounters.record(() => rig.playFrames(30));
      expect(counts['EditorScaffold'], isNull, reason: '$counts');
      expect(counts['PreviewRegion'], isNull, reason: '$counts');
      expect(counts[TextOverlayPainter.paintCounter], inInclusiveRange(25, 31), reason: '$counts');
    });

    testWidgets('a ghost project is painted by the overlay only', (tester) async {
      final rig = await PreviewRig.pump(tester, project: karaokeProject);
      final shown = rig.state.project!;
      final track = shown.tracks.firstWhere((t) => t.kind == TrackKind.subtitle);
      final ghostEdit = EditSession(shown);
      expect(ghostEdit.apply(SetCueText(track.items.single.id, 'A suggested line')).changed, isTrue);
      final ghost = ghostEdit.project;
      TextOverlayPainter painter() =>
          tester.widgetList<CustomPaint>(find.byType(CustomPaint)).map((c) => c.painter).whereType<TextOverlayPainter>().single;
      expect(identical(painter().project, shown), isTrue);
      final calls = rig.engine.calls.length;
      final entries = rig.editor.session.historyEntries.length;
      rig.container.read(previewGhostProjectProvider(rig.id).notifier).state = ghost;
      await tester.pump();
      expect(identical(painter().project, ghost), isTrue, reason: 'the overlay paints the ghost');
      expect(identical(rig.state.project, shown), isTrue, reason: 'EditorState never sees it');
      expect(rig.editor.session.historyEntries.length, entries);
      await rig.settle();
      expect(rig.engine.calls.length, calls, reason: 'nothing reaches PlanSync or the engine');
      rig.container.read(previewGhostProjectProvider(rig.id).notifier).state = null;
      await tester.pump();
      expect(identical(painter().project, shown), isTrue);
    });

    testWidgets('the ghostProject input wins over the shown project and the provider', (tester) async {
      EditProject? ghost;
      EditProject project(FakeProjectRepository repo) {
        final p = karaokeProject(repo);
        final edit = EditSession(p);
        final cue = p.tracks.firstWhere((t) => t.kind == TrackKind.subtitle).items.single.id;
        expect(edit.apply(SetCueText(cue, 'Ghost line')).changed, isTrue);
        ghost = edit.project;
        return p;
      }

      final geometry = CanvasGeometry.letterbox(const Size(1920, 1080), const Size(384, 216));
      final rig = await PreviewRig.pump(
        tester,
        project: project,
        home: (id) => SizedBox(width: 384, height: 216, child: TextOverlayLayer(geometry: geometry, ghostProject: ghost)),
      );
      final painter = tester.widget<CustomPaint>(find.descendant(of: find.byType(TextOverlayLayer), matching: find.byType(CustomPaint))).painter!
          as TextOverlayPainter;
      expect(identical(painter.project, ghost), isTrue);
      expect(identical(rig.state.project, ghost), isFalse);
    });
  });
}
