// OWNER: API-01
//
// The public surface of ARCH §12.1-12.5 exists, the package obeys ARCH §4.2 rule 3, and every
// public type has dartdoc that points at the architecture (BUILD_PLAN API-01 acceptance criteria).

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_render/dovo_render.dart';
import 'package:dovo_render/plan.dart' show TimeRange;
import 'package:dovo_render/testing.dart';

Directory _pkg() {
  var d = Directory.current;
  while (!File('${d.path}/pubspec.yaml').existsSync() || !d.path.endsWith('dovo_render')) {
    final parent = d.parent;
    if (parent.path == d.path) {
      throw StateError('package root not found from ${Directory.current.path}');
    }
    d = parent;
  }
  return d;
}

void main() {
  test('every type named in ARCH §12.1-12.5 is exported', () {
    final types = <Type>[
      // 12.1
      EngineMedia, EditorEngineConfig, EditorEngine, EditCompatibility, Editable, NotEditable, CacheTrimLevel, EngineSignal,
      MemoryWarningSignal, ThermalSignal, ThermalLevel,
      // 12.2
      PreviewConfig, PreviewSession, PreviewClock, SeekAck, PlanAck, SeekKind, PreviewQuality, PreviewEditingMode, PreviewEvent,
      NormalPreviewMode, CropSourceMode, MatteMode, PreviewFirstFrame, PreviewStalled, PreviewRecovered, PreviewDegraded,
      PreviewSurfaceLost, PreviewFailedEvent, LookSpec, RenderedRange,
      // 12.3
      ThumbnailSource, ThumbnailRequest, ThumbnailTile, ThumbnailHandle, ThumbPriority, WaveformSource, WaveformPeaks, MediaJobs,
      MediaJob, JobPriority, GeneratedAsset, ProxyStatus, SpeechAudioJobRequest, ExtractedSpeechAudio,
      // 12.4
      ExportService, ExportPreflight, ExportJob, ExportJobState, ExportRunning, ExportResumable, ExportInterrupted,
      ExportCompletedWhileDetached, ExportDetachedHandoff, ExportProgress, ExportPhase, ExportResult, ExportWarning, VoiceRecorder,
      RecordingSession, MicPermission, RecordedAsset, RecordingInterruption, MediaPicker, MediaPickRequest, MediaPickSource,
      MediaPickKind, FileHandoff, FileHandoffResult, FileHandoffOutcome, MediaAccess, BackgroundWorkGuard, BackgroundLease,
      ExternalDropTarget, ExternalDrop, PowerState, ExportNotificationTexts,
      // 12.5
      EditorCapabilities, DeviceTier, BackgroundExportKind, EngineErrorCode, EngineFailure, EngineError, EngineCancelled,
      UnsupportedReasons,
      // re-exported plan and media types (D-27)
      PickedMedia, MediaProbe, EncodeSettings, RenderPlan, RenderPlanPatch, PlanTransient, MediaAccessPort, ResolvedMedia,
      ExportContainer, VideoCodec,
      // D-33 placeholders
      PlanTransport, RenderMath, FontResolver, TextLayoutEngine, TextSpriteRasterizer, VspriteCodec,
      SpritePrepass,
    ];
    expect(types, everyElement(isNotNull));
    expect(types.toSet().length, greaterThan(80));
  });

  test('the INT-06 render-preview additions (D-45) are part of the surface', () {
    final engine = FakeEditorEngine();
    final MediaJobs jobs = engine.jobs;
    final MediaJob<GeneratedAsset> Function(RenderPlan, {required String outputPath}) renderPreview = jobs.renderPreview;
    final BackgroundWorkGuard background = engine.background;
    final Future<PowerState> Function() powerState = background.powerState;
    final Stream<PowerState> powerStateChanged = background.powerStateChanged;
    Future<void> Function(List<RenderedRange>) setRenderedRanges(PreviewSession s) => s.setRenderedRanges;
    expect([renderPreview, powerState, powerStateChanged, setRenderedRanges], everyElement(isNotNull));
    expect(renderPreviewDirName, 'renders');
    const range = RenderedRange(range: TimeRange(0, 1000), uri: 'file:///c/renders/a.mp4', hash: 'h');
    expect([range.range, range.uri, range.hash], hasLength(3));
    const power = PowerState(charging: true, lowPowerMode: false);
    expect([power.charging, power.lowPowerMode], [true, false]);
    expect(renderedRangesProblem(const [range]), isNull);
    expect(RenderPreviewContractProbe, isNotNull);
  });

  test('the INT-07 additions are part of the surface', () {
    final engine = FakeEditorEngine();
    final MediaAccess access = engine.access;
    final Future<String> Function(PickedMedia, String) materializePick = access.materializePick;
    final VoiceRecorder recorder = engine.recorder;
    final Future<bool> Function() isRecording = recorder.isRecording;
    final Stream<bool> recordingChanged = recorder.recordingChanged;
    final ExportService exporter = engine.exporter;
    final Future<ExportJob> Function(RenderPlan, EncodeSettings,
        {required String outputPath,
        required String title,
        ExportDetachedHandoff whenDetached,
        ExportNotificationTexts? notificationTexts}) start = exporter.start;
    expect([materializePick, isRecording, recordingChanged, start], everyElement(isNotNull));
    const config = EditorEngineConfig(cacheRoot: 'c', supportRoot: 's');
    expect(config.exportNotificationTexts, const ExportNotificationTexts());
    expect(IntegrationContractProbe, isNotNull);
  });

  test('capabilities carry every field of ARCH §12.5', () {
    const c = EditorCapabilities(supported: true);
    expect([
      c.supported, c.unsupportedReason, c.tier, c.lowMemoryDevice, c.h264Encode, c.hevcEncode, c.hardwareH264, c.hardwareHevc,
      c.movContainer, c.maxExportSize, c.maxFpsByHeight, c.maxConcurrentVideoLayers, c.maxVisualSequences, c.maxTextureSize,
      c.maxPreviewLongSide, c.backgroundKind, c.backgroundGpu, c.voiceRecording, c.proxiesRecommended, c.holdFrame, c.fpsUpconversion,
      c.externalDrop, c.minSpeed, c.maxSpeed, c.maxAudioSpeed, c.maxLutSize, c.planVersions, //
    ], hasLength(27));
    expect(c.minSpeed, 0.1);
    expect(c.maxSpeed, 10);
    expect(c.maxAudioSpeed, 4);
    expect(c.maxLutSize, 65);
    expect(c.planVersions, [1]);
    expect(DeviceTier.values.map((e) => e.name), ['minimal', 'low', 'mid', 'high']);
    expect(BackgroundExportKind.values.map((e) => e.name), ['none', 'paused', 'continued', 'foregroundService']);
    expect(
      EngineErrorCode.values.map((e) => e.name),
      [
        'mediaOffline', 'permissionDenied', 'unsupportedMedia', 'decoderInitFailed', 'decodeFailed', 'encoderUnavailable',
        'encoderSizeLimit', 'encodingFailed', 'diskFull', 'io', 'planInvalid', 'planOutOfSync', 'gpuUnavailable', 'surfaceLost',
        'interrupted', 'cancelled', 'busy', 'notSupportedOnDevice', 'internal', //
      ],
    );
  });

  test("dependency rule 3 (ARCH §4.2): only flutter, characters, collection, crypto, meta and dovo_data's files barrel", () {
    final pkg = _pkg();
    final pubspec = File('${pkg.path}/pubspec.yaml').readAsStringSync();
    final deps = RegExp(r'^dependencies:\n((?:  .*\n|\n)*)', multiLine: true).firstMatch(pubspec)!.group(1)!;
    final names = RegExp(r'^  (\w+):', multiLine: true).allMatches(deps).map((m) => m.group(1)).toSet();
    expect(names, {'flutter', 'characters', 'collection', 'crypto', 'meta', 'dovo_data'});

    final bad = <String>[];
    final allowed = RegExp(
        r'''^(?:import|export)\s+['"](dart:[a-z_]+|package:(flutter|characters|collection|crypto|meta|dovo_render|flutter_test)/[^'"]*|package:dovo_data/files\.dart|[^:'"]+)['"]''');
    // The plugin bridge (lib/bridge.dart, lib/src/bridge/) is not the contract: it talks to the
    // native engine and may use dart:io; the root architecture test keeps everyone but the app
    // root and the example host off it (rule 4).
    for (final f in Directory('${pkg.path}/lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart') && !f.path.endsWith('/lib/bridge.dart') && !f.path.contains('/lib/src/bridge/'))) {
      for (final line in f.readAsLinesSync().where((l) => l.startsWith('import ') || l.startsWith('export '))) {
        if (!allowed.hasMatch(line)) {
          bad.add('${f.path}: $line');
        }
        if (const ['package:flutter/material.dart', 'package:flutter/cupertino.dart', 'package:material_ui/', 'package:cupertino_ui/']
            .any(line.contains)) {
          bad.add('Material/Cupertino chrome: ${f.path}: $line');
        }
        if (line.contains("'dart:io'") || line.contains('"dart:io"')) {
          bad.add('dart:io in the contract package: ${f.path}');
        }
      }
    }
    expect(bad, isEmpty);
  });

  test('flutter_test is only a dev dependency and lib/ never imports it', () {
    final pkg = _pkg();
    for (final f in Directory('${pkg.path}/lib').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'))) {
      expect(f.readAsStringSync(), isNot(contains('package:flutter_test')), reason: f.path);
    }
  });

  test('every public top-level type of the engine contract has dartdoc that links an ARCH section or decision', () {
    final pkg = _pkg();
    final decl = RegExp(r'^(?:(?:abstract|sealed|final|base|interface|mixin|class)\s+)*(?:class|enum|typedef|mixin)\s+([A-Za-z]\w*)');
    // The pure plan data (plan.dart, photo.dart, beauty.dart barrels) documents its types by field;
    // the plugin bridge holds the generated Pigeon messages and is not the contract.
    const dataFolders = ['beauty', 'bridge', 'color', 'geometry', 'ids', 'media', 'photo', 'plan', 'text', 'time'];
    final missing = <String>[];
    var count = 0;
    for (final f in Directory('${pkg.path}/lib/src').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'))) {
      if (dataFolders.contains(f.path.split('lib/src/').last.split('/').first)) {
        continue;
      }
      final lines = f.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final m = decl.firstMatch(lines[i]);
        if (m == null) {
          continue;
        }
        count++;
        final doc = <String>[];
        var k = i - 1;
        while (k >= 0 && (lines[k].startsWith('///') || lines[k].startsWith('@'))) {
          if (lines[k].startsWith('///')) {
            doc.add(lines[k]);
          }
          k--;
        }
        final text = doc.join('\n');
        if (!RegExp(r'ARCH §|D-\d\d|BUILD_PLAN|ai\.md|ux\.md').hasMatch(text)) {
          missing.add('${f.path.split('lib/src/').last}: ${m.group(1)}');
        }
      }
    }
    expect(count, greaterThan(80));
    expect(missing, isEmpty);
  });
}
