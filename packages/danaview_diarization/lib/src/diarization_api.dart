// OWNER: AIS-45
//
// The public contract of the plugin (AIS-45 spec): `diarize(wavPath, {numSpeakers?, maxSpeakers 8})
// → SpeakerTimeline` on a background isolate, cancellable, with progress. Model files arrive only
// as paths (danaview_transcription's SpeakerModelStore downloads them after consent); this package
// never opens a connection (rules 18, 21).

import 'package:meta/meta.dart';

import 'speaker_timeline.dart';

/// The two model files of a speaker pack, as installed by the speaker-model store.
@immutable
final class DiarizationModelFiles {
  /// Creates the record.
  const DiarizationModelFiles({required this.segmentationPath, required this.embeddingPath});

  /// pyannote segmentation 3.0 ONNX file.
  final String segmentationPath;

  /// Speaker-embedding ONNX file (TitaNet-small).
  final String embeddingPath;
}

/// Engine settings. The defaults are the AIS-44 recommendation the owner accepted on 2026-11-23.
@immutable
final class DiarizationSettings {
  /// Creates settings.
  const DiarizationSettings({
    this.clusteringThreshold = 0.7,
    this.numThreads = 2,
    this.minDurationOn = 0.2,
    this.minDurationOff = 0.5,
    this.blockSeconds = 600,
    this.minTailBlockSeconds = 60,
    this.linkSimilarity = 0.5,
    this.linkSampleSeconds = 20,
  })  : assert(clusteringThreshold > 0),
        assert(numThreads > 0),
        assert(blockSeconds >= 30),
        assert(linkSimilarity > -1 && linkSimilarity < 1);

  /// sherpa-onnx fast-clustering threshold when the speaker count is unknown (TitaNet: 0.7).
  final double clusteringThreshold;

  /// Inference threads for segmentation and embeddings.
  final int numThreads;

  /// Shortest speech region kept, seconds (sherpa-onnx default).
  final double minDurationOn;

  /// Shortest gap kept between regions, seconds. AIS-44 §5: keep ≤ 0.5 s or short overlapping
  /// interjections merge.
  final double minDurationOff;

  /// Long media is diarized in blocks of this many seconds (AIS-44 §6.2, §10.4: ~10 minutes keeps
  /// the peak near 330-380 MB) and speakers are linked across blocks by centroid cosine.
  final int blockSeconds;

  /// A last block shorter than this joins the block before it.
  final int minTailBlockSeconds;

  /// Cosine similarity at or above which a block's speaker joins an earlier block's speaker.
  final double linkSimilarity;

  /// Seconds of a speaker's clean (non-overlapped) speech used for its block embedding.
  final int linkSampleSeconds;
}

/// Phases of a diarization job.
enum DiarizationPhase {
  /// Loading the runtime and the models.
  loading,

  /// Segmenting, embedding and clustering (per block).
  diarizing,

  /// Linking speakers across blocks.
  linking,
}

/// One progress sample.
@immutable
final class DiarizationProgress {
  /// Creates a sample.
  const DiarizationProgress({required this.phase, required this.fraction, this.block = 0, this.blocks = 1});

  /// Current phase.
  final DiarizationPhase phase;

  /// 0..1 over the whole job, never decreasing.
  final double fraction;

  /// 0-based block being processed.
  final int block;

  /// Number of blocks.
  final int blocks;

  @override
  String toString() => 'DiarizationProgress($phase, ${(fraction * 100).toStringAsFixed(1)}%)';
}

/// Why a diarization job failed.
enum DiarizationFailureKind {
  /// The caller cancelled.
  cancelled,

  /// The WAV is missing or unreadable.
  audioUnreadable,

  /// The WAV is not 16 kHz mono PCM s16 / float32.
  audioUnsupported,

  /// A model file is missing.
  modelsMissing,

  /// The engine could not load a model (damaged file: the caller marks the pack corrupt).
  modelLoadFailed,

  /// The sherpa-onnx runtime is not on this device (Android before its feature module is
  /// installed, an unsupported platform).
  runtimeUnavailable,

  /// Anything else.
  internal,
}

/// A typed diarization failure. Its text never carries a path or file name (rule 30).
@immutable
final class DiarizationFailure implements Exception {
  /// Creates a failure.
  const DiarizationFailure(this.kind);

  /// The kind.
  final DiarizationFailureKind kind;

  @override
  bool operator ==(Object other) => other is DiarizationFailure && other.kind == kind;

  @override
  int get hashCode => kind.hashCode;

  @override
  String toString() => 'DiarizationFailure(${kind.name})';
}

/// One running diarization.
abstract interface class DiarizationJob {
  /// Progress samples. Broadcast; closes when the job ends.
  Stream<DiarizationProgress> get progress;

  /// Completes with the timeline; fails with [DiarizationFailure].
  Future<SpeakerTimeline> get result;

  /// Stops the job. [result] fails with [DiarizationFailureKind.cancelled] at once; the native
  /// work stops at its next progress check and frees its memory. Nothing is written to disk.
  void cancel();
}

/// Finds who speaks when.
abstract interface class SpeakerDiarizer {
  /// Diarizes the 16 kHz mono speech WAV at [wavPath]. With [numSpeakers] the count is forced
  /// (1..[maxSpeakers]); otherwise it is estimated with the clustering threshold and capped at
  /// [maxSpeakers] (at most 8, D-70c).
  DiarizationJob diarize(String wavPath, {int? numSpeakers, int maxSpeakers = 8});
}
