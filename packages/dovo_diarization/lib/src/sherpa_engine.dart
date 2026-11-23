// OWNER: AIS-45
//
// The production DiarizationEngine over the stock `sherpa_onnx` package (owner decision
// 2026-11-23, AIS-44 §8 item 1, option A). It runs only inside the worker isolate, which loads the
// native bindings itself (each isolate has its own FFI state). Debug output is off so sherpa-onnx
// never prints the model paths (rule 30). The models are loaded from the paths given; nothing here
// touches the network (rules 18, 21).

import 'dart:io';
import 'dart:typed_data';

import 'package:sherpa_onnx/sherpa_onnx.dart' as sherpa;

import 'diarization_api.dart';
import 'diarization_core.dart';
import 'wav_reader.dart' show diarizationSampleRate;

/// Loads the sherpa-onnx native library into the calling isolate. [libraryDirectory] is only for
/// hosts whose process does not already carry the library (the macOS `flutter test` host); apps
/// pass null (iOS links it into the process; Android opens it by name). Throws
/// `DiarizationFailure(runtimeUnavailable)` when the library or one of its symbols is missing.
void loadSherpaRuntime([String? libraryDirectory]) {
  try {
    sherpa.initBindings(libraryDirectory);
  } on Object {
    throw const DiarizationFailure(DiarizationFailureKind.runtimeUnavailable);
  }
}

/// sherpa-onnx offline speaker diarization with pyannote segmentation and a speaker-embedding model.
final class SherpaDiarizationEngine implements DiarizationEngine {
  SherpaDiarizationEngine._(this._models, this._settings);

  /// Loads the runtime (see [loadSherpaRuntime]) and checks the model files; the models
  /// themselves load on first use. Throws [DiarizationFailure].
  factory SherpaDiarizationEngine.load(DiarizationModelFiles models, DiarizationSettings settings, {String? libraryDirectory}) {
    if (!File(models.segmentationPath).existsSync() || !File(models.embeddingPath).existsSync()) {
      throw const DiarizationFailure(DiarizationFailureKind.modelsMissing);
    }
    loadSherpaRuntime(libraryDirectory);
    final engine = SherpaDiarizationEngine._(models, settings);
    // Load once up front so a damaged model fails before any audio work.
    engine._diarizer(-1);
    return engine;
  }

  final DiarizationModelFiles _models;
  final DiarizationSettings _settings;

  int? _clusters;
  sherpa.OfflineSpeakerDiarization? _sd;
  sherpa.SpeakerEmbeddingExtractor? _extractor;

  sherpa.OfflineSpeakerDiarization _diarizer(int numClusters) {
    final current = _sd;
    if (current != null && _clusters == numClusters) return current;
    // One diarizer at a time: each holds both models in memory.
    current?.free();
    _sd = null;
    final config = sherpa.OfflineSpeakerDiarizationConfig(
      segmentation: sherpa.OfflineSpeakerSegmentationModelConfig(
        pyannote: sherpa.OfflineSpeakerSegmentationPyannoteModelConfig(model: _models.segmentationPath),
        numThreads: _settings.numThreads,
        debug: false,
      ),
      embedding: sherpa.SpeakerEmbeddingExtractorConfig(model: _models.embeddingPath, numThreads: _settings.numThreads, debug: false),
      clustering: sherpa.FastClusteringConfig(numClusters: numClusters, threshold: _settings.clusteringThreshold),
      minDurationOn: _settings.minDurationOn,
      minDurationOff: _settings.minDurationOff,
    );
    final sherpa.OfflineSpeakerDiarization sd;
    try {
      sd = sherpa.OfflineSpeakerDiarization(config);
    } on Object {
      throw const DiarizationFailure(DiarizationFailureKind.modelLoadFailed);
    }
    if (sd.sampleRate != diarizationSampleRate) {
      sd.free();
      throw const DiarizationFailure(DiarizationFailureKind.modelLoadFailed);
    }
    _sd = sd;
    _clusters = numClusters;
    return sd;
  }

  @override
  List<EngineSegment> diarize(Float32List samples, {required int numClusters, required bool Function(double fraction) onProgress}) {
    final sd = _diarizer(numClusters > 0 ? numClusters : -1);
    final segments = sd.processWithCallback(
      samples: samples,
      callback: (done, total) => onProgress(total > 0 ? done / total : 0) ? 0 : 1,
    );
    return [for (final s in segments) EngineSegment(s.start, s.end, s.speaker)];
  }

  @override
  Float32List? embed(Float32List samples) {
    final sherpa.SpeakerEmbeddingExtractor extractor;
    try {
      extractor = _extractor ??= sherpa.SpeakerEmbeddingExtractor(
        config: sherpa.SpeakerEmbeddingExtractorConfig(model: _models.embeddingPath, numThreads: _settings.numThreads, debug: false),
      );
    } on Object {
      throw const DiarizationFailure(DiarizationFailureKind.modelLoadFailed);
    }
    final stream = extractor.createStream();
    try {
      stream
        ..acceptWaveform(samples: samples, sampleRate: diarizationSampleRate)
        ..inputFinished();
      if (!extractor.isReady(stream)) return null;
      final e = extractor.compute(stream);
      return e.isEmpty ? null : e;
    } finally {
      stream.free();
    }
  }

  @override
  void dispose() {
    _sd?.free();
    _sd = null;
    _extractor?.free();
    _extractor = null;
  }
}
