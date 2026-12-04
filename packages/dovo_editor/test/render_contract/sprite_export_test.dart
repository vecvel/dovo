// OWNER: API-04
//
// The sprite pre-pass with a video project (ARCH §10.3, §14.1 step 4): the hand-off to CORE-33
// `compileExport` and the V-D7 host benchmark (1,000 cues; the device measurement is QA-04's).
// The wall-clock host limit is 4× looser without DV_PERF_STRICT=1.

import 'dart:io';
import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_data/files.dart';
import 'package:dovo_editor_core/model.dart';
import 'package:dovo_editor_core/plan.dart';
import 'package:dovo_render/dovo_render.dart';
import 'package:dovo_render/plan.dart';

import 'support.dart';

/// DV_PERF_STRICT=1 (a quiet dev Mac) asserts the absolute budget; otherwise (a loaded CI runner)
/// [_looseFactor] times it.
final bool _perfStrict = Platform.environment['DV_PERF_STRICT'] == '1';
const int _looseFactor = 4;
String get _perfMode => _perfStrict ? 'DV_PERF_STRICT=1' : 'loose ×$_looseFactor, no DV_PERF_STRICT';

final DateTime _when = DateTime.utc(2026, 10, 10);

/// A project with a video clip, a typewriter title and a burned subtitle track of [cues] cues.
EditProject exportProject({int cues = 3}) {
  final rate = FrameRate.fps30;
  TimeUs f(int k) => rate.timeOfFrame(k);
  final asset = MediaAsset(
    id: const MediaId('md_v'),
    kind: MediaKind.video,
    displayName: 'v',
    locator: AppRelativeLocator(AppRoot.documents, 'v.mp4'),
    ownership: MediaOwnership.managedCopy,
    fingerprint: const MediaFingerprint(sizeBytes: 1, quickHash: 'qh_v'),
    probe: MediaProbe(kind: MediaKind.video, duration: 7200 * microsPerSecond, hasVideo: true, width: 1920, height: 1080),
    origin: MediaOrigin.files,
    addedAt: _when,
  );
  final cueLen = math.max(1, 3600 * 30 ~/ math.max(cues, 1)) ;
  return EditProject(
    id: const ProjectId('pr_prepass'),
    meta: ProjectMeta(name: 'prepass', createdAt: _when, updatedAt: _when),
    timeline: Timeline(settings: const ProjectSettings(), revision: 1, tracks: [
      Track(id: const TrackId('tr_main'), kind: TrackKind.video, isMain: true, items: [
        MediaClip(id: const ItemId('it_v'), start: 0, duration: f(3600 * 30), media: const MediaId('md_v'), visual: VisualProps.neutral),
      ]),
      Track(id: const TrackId('tr_text'), kind: TrackKind.text, items: [
        TextItem(
          id: const ItemId('it_title'),
          start: 0,
          duration: f(90),
          text: 'Typed title',
          animation: TextAnimation(inKind: TextAnimKind.typewriter, inDuration: f(30)),
        ),
      ]),
      Track(
        id: const TrackId('tr_sub'),
        kind: TrackKind.subtitle,
        subtitle: const SubtitleTrackData(),
        items: [
          for (var i = 0; i < cues; i++)
            SubtitleCue(id: ItemId('it_cue$i'), start: f(i * cueLen), duration: f((i + 1) * cueLen) - f(i * cueLen), text: 'Cue number $i, <i>spoken</i> words'),
        ],
      ),
    ]),
    pool: MediaPool({asset.id: asset}),
  );
}

PlanAssetResolver resolverOf(EditProject p) =>
    MapPlanAssetResolver(originals: {const MediaId('md_v'): const ResolvedMedia(uri: 'file:///media/v.mp4', fingerprint: 'qh_v')});
void main() {
  late Directory tmp;
  setUpAll(loadFigtree);
  setUp(() => tmp = Directory.systemTemp.createTempSync('dovo_sprites_'));
  tearDown(() => tmp.deleteSync(recursive: true));

  test('hand-off to compileExport: sprite assets, base and the typewriter reveal channel', () async {
    final project = exportProject();
    final settings = ExportSettings();
    final engine = TextLayoutEngine();
    final requests = exportSpriteRequests(project, settings, metrics: engine);
    expect(requests, hasLength(4));
    expect(requests.where((r) => r.reveal), hasLength(1));
    // Without sprites the export is blocked.
    final blocked = compileExport(project, settings, SpriteManifest.empty, resolver: resolverOf(project), spriteRequests: requests);
    expect(blocked, isA<ExportBlocked>());
    expect((blocked as ExportBlocked).missingSprites.toSet(), {for (final r in requests) r.key});

    final manifest = await SpritePrepass(rasterizer: TextSpriteRasterizer(engine: engine)).run(requests, cacheDir: tmp.path);
    final ready = compileExport(project, settings, manifest, resolver: resolverOf(project), spriteRequests: requests);
    expect(ready, isA<ExportReady>());
    final plan = (ready as ExportReady).plan;
    expect(PlanValidator.validate(plan), isEmpty);
    final title = plan.layers.singleWhere((l) => l.id == 'it_title#v');
    final asset = plan.assets[title.asset]!;
    final file = manifest[requests.firstWhere((r) => r.reveal).key]!;
    expect(asset.uri, file.uri);
    expect(asset.reveal, isTrue);
    expect(title.anim[PlanChannels.reveal], isNotEmpty);
    expect(title.anim[PlanChannels.reveal]!.last.v, 'Typed title'.length.toDouble());
    // Plan sscale = file sscale / exportScale (1 for a 1080p export of a 1080p project);
    // base = sprite size / plan sscale = the layout's raster extent, rounded up to whole sprite px.
    final exportScale = exportScaleOf(project.settings.canvas, const Size2(1920, 1080));
    expect(exportScale, 1);
    expect(asset.sscale, closeTo(file.sscale / exportScale, 1e-9));
    expect(title.base!.w, closeTo(file.sw / asset.sscale!, 1e-6));
    expect(title.base!.h, closeTo(file.sh / asset.sscale!, 1e-6));
    final layout = engine.layoutSpec(textLayoutSpecFromJson(requests.firstWhere((r) => r.reveal).layoutSpec));
    expect(title.base!.w, inInclusiveRange(layout.rasterSize.width, layout.rasterSize.width + 1 / file.sscale));
  });

  test('V-D7 host benchmark: 1,000 cues prepared <= 8 s', () async {
    final project = exportProject(cues: 1000);
    final engine = TextLayoutEngine();
    final requests = exportSpriteRequests(project, ExportSettings(), metrics: engine);
    expect(requests.length, 1001);
    final pass = SpritePrepass(rasterizer: TextSpriteRasterizer(engine: engine));
    final watch = Stopwatch()..start();
    final m = await pass.run(requests, cacheDir: tmp.path);
    watch.stop();
    // ignore: avoid_print
    print('V-D7 host: ${requests.length} sprites in ${watch.elapsedMilliseconds} ms, '
        'max UI slice ${pass.stats.maxSliceMicros} µs, ${pass.stats.sliceMicros.length} slices');
    expect(m.files, hasLength(1001));
    expect(watch.elapsed, lessThanOrEqualTo(const Duration(seconds: 8) * (_perfStrict ? 1 : _looseFactor)),
        reason: '${watch.elapsedMilliseconds} ms ($_perfMode)');
  }, timeout: const Timeout(Duration(minutes: 2)));}
