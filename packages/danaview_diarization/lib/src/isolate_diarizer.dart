// OWNER: AIS-45
//
// SpeakerDiarizer on a background isolate (AIS-45 spec). The worker opens the WAV, loads the
// sherpa-onnx runtime and the models, and runs DiarizationRun block by block; the main isolate only
// receives progress and the result. Cancellation is a native int32 flag both isolates see: the
// worker polls it between steps and from sherpa-onnx's progress callback (a blocking FFI call
// cannot read a port), so `cancel()` answers at once and the worker frees its native memory on
// its own. The flag is freed only after the worker has exited. Nothing is written to disk, and no
// message carries a path or an error text (rule 30).

import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';

import 'package:ffi/ffi.dart';
import 'package:meta/meta.dart';

import 'diarization_api.dart';
import 'diarization_core.dart';
import 'sherpa_engine.dart';
import 'speaker_timeline.dart';
import 'wav_reader.dart';

/// Makes the engine inside the worker isolate (tests pass a scripted one).
typedef DiarizationEngineFactory = DiarizationEngine Function(DiarizationModelFiles models, DiarizationSettings settings);

/// The production [SpeakerDiarizer]: sherpa-onnx on a background isolate.
final class IsolateSpeakerDiarizer implements SpeakerDiarizer {
  /// Creates a diarizer over the installed [models]. [nativeLibraryDirectory] is for hosts whose
  /// process lacks the library (the macOS test host); apps leave it null.
  IsolateSpeakerDiarizer({
    required this.models,
    this.settings = const DiarizationSettings(),
    this.nativeLibraryDirectory,
    @visibleForTesting this.engineFactory,
  });

  /// The model files.
  final DiarizationModelFiles models;

  /// Engine settings.
  final DiarizationSettings settings;

  /// Directory of the sherpa-onnx library for non-app hosts.
  final String? nativeLibraryDirectory;

  /// Test seam: the engine made inside the worker (default: sherpa-onnx).
  final DiarizationEngineFactory? engineFactory;

  @override
  DiarizationJob diarize(String wavPath, {int? numSpeakers, int maxSpeakers = 8}) {
    if (maxSpeakers < 1 || maxSpeakers > 8) throw ArgumentError.value(maxSpeakers, 'maxSpeakers', 'must be 1..8');
    if (numSpeakers != null && (numSpeakers < 1 || numSpeakers > maxSpeakers)) {
      throw ArgumentError.value(numSpeakers, 'numSpeakers', 'must be 1..maxSpeakers');
    }
    return _IsolateJob.start(_WorkerArgs(
      wavPath: wavPath,
      models: models,
      settings: settings,
      numSpeakers: numSpeakers,
      maxSpeakers: maxSpeakers,
      libraryDirectory: nativeLibraryDirectory,
      engineFactory: engineFactory,
    ));
  }
}

final class _WorkerArgs {
  _WorkerArgs({
    required this.wavPath,
    required this.models,
    required this.settings,
    required this.numSpeakers,
    required this.maxSpeakers,
    required this.libraryDirectory,
    required this.engineFactory,
  });

  final String wavPath;
  final DiarizationModelFiles models;
  final DiarizationSettings settings;
  final int? numSpeakers;
  final int maxSpeakers;
  final String? libraryDirectory;
  final DiarizationEngineFactory? engineFactory;
  late SendPort port;
  late int cancelAddress;
}

final class _IsolateJob implements DiarizationJob {
  _IsolateJob._();

  static _IsolateJob start(_WorkerArgs args) {
    final job = _IsolateJob._();
    job._result.future.ignore();
    unawaited(job._spawn(args));
    return job;
  }

  final StreamController<DiarizationProgress> _progress = StreamController<DiarizationProgress>.broadcast();
  final Completer<SpeakerTimeline> _result = Completer<SpeakerTimeline>();
  // One port for the worker's messages and its exit notice (null), so the exit can never
  // overtake the result.
  final ReceivePort _messages = ReceivePort('danaview-diarization');
  final Pointer<Int32> _flag = calloc<Int32>();
  bool _freed = false;

  @override
  Stream<DiarizationProgress> get progress => _progress.stream;

  @override
  Future<SpeakerTimeline> get result => _result.future;

  @override
  void cancel() {
    if (!_freed) _flag.value = 1;
    _fail(DiarizationFailureKind.cancelled);
  }

  Future<void> _spawn(_WorkerArgs args) async {
    _messages.listen(_onMessage);
    args
      ..port = _messages.sendPort
      ..cancelAddress = _flag.address;
    try {
      await Isolate.spawn<_WorkerArgs>(_workerMain, args, onExit: _messages.sendPort, errorsAreFatal: true, debugName: 'danaview-diarization');
    } on Object {
      _fail(DiarizationFailureKind.internal);
      _onExit();
    }
  }

  void _onMessage(Object? message) {
    if (message == null) return _onExit();
    if (message is! List || message.isEmpty) return;
    switch (message[0]) {
      case 'p':
        if (_result.isCompleted || _progress.isClosed) return;
        _progress.add(DiarizationProgress(
          phase: DiarizationPhase.values[message[1] as int],
          fraction: message[2] as double,
          block: message[3] as int,
          blocks: message[4] as int,
        ));
      case 'r':
        final timeline = SpeakerTimeline.tryParse(message[1]);
        if (timeline == null) {
          _fail(DiarizationFailureKind.internal);
        } else if (!_result.isCompleted) {
          _result.complete(timeline);
          unawaited(_progress.close());
        }
      case 'e':
        _fail(DiarizationFailureKind.values[message[1] as int]);
    }
  }

  void _fail(DiarizationFailureKind kind) {
    if (!_result.isCompleted) _result.completeError(DiarizationFailure(kind));
    if (!_progress.isClosed) unawaited(_progress.close());
  }

  void _onExit() {
    // An exit without an answer is a crash of the worker (or a fatal error it could not report).
    _fail(DiarizationFailureKind.internal);
    _messages.close();
    if (!_freed) {
      _freed = true;
      calloc.free(_flag);
    }
  }
}

void _workerMain(_WorkerArgs args) {
  final flag = Pointer<Int32>.fromAddress(args.cancelAddress);
  bool cancelled() => flag.value != 0;
  var lastSent = -1.0;
  var lastPhase = -1;
  void send(DiarizationProgress p) {
    // ~200 samples per job at most, plus every phase change and the end.
    if (p.phase.index == lastPhase && p.fraction - lastSent < 0.005 && p.fraction < 1) return;
    lastSent = p.fraction;
    lastPhase = p.phase.index;
    args.port.send(['p', p.phase.index, p.fraction, p.block, p.blocks]);
  }

  WavBlockReader? reader;
  DiarizationEngine? engine;
  try {
    reader = WavBlockReader.open(args.wavPath);
    if (cancelled()) throw const DiarizationFailure(DiarizationFailureKind.cancelled);
    final factory = args.engineFactory;
    engine = factory != null
        ? factory(args.models, args.settings)
        : SherpaDiarizationEngine.load(args.models, args.settings, libraryDirectory: args.libraryDirectory);
    final open = reader;
    final timeline = DiarizationRun(
      engine: engine,
      frameCount: open.info.frameCount,
      read: open.read,
      settings: args.settings,
      isCancelled: cancelled,
      onProgress: send,
      numSpeakers: args.numSpeakers,
      maxSpeakers: args.maxSpeakers,
    ).run();
    if (cancelled()) throw const DiarizationFailure(DiarizationFailureKind.cancelled);
    args.port.send(['r', timeline.toJson()]);
  } on DiarizationFailure catch (f) {
    args.port.send(['e', f.kind.index]);
  } on Object {
    // Never forward the error text: it may hold a path (rule 30).
    args.port.send(['e', DiarizationFailureKind.internal.index]);
  } finally {
    try {
      engine?.dispose();
    } on Object {
      // Best effort.
    }
    reader?.close();
  }
}
