// Running a photo tool on full-size pictures: its jobs (one per file it makes) one at a time, so a
// batch of 48 MP photos never holds more than one job's pictures (the engine itself works in bands
// and tiles). Each job opens its inputs, runs its chain into a new file in the run's folder and
// closes them again (a job may first try candidate chains in memory, as Compress does to fit a
// file size); a job that fails is recorded with the photos it read and the run goes on;
// cancel stops the job running and the rest. Pure Dart (dart:io for sizes); nothing is logged.

import 'dart:async';
import 'dart:io';

import 'package:dovo_render/image.dart';
import 'package:meta/meta.dart';

import 'quick_tool_input.dart';
import 'quick_tool_output.dart';

/// One file a run makes: a chain over some of the run's photos.
@immutable
final class QuickToolJob {
  /// A job reading the photos at [inputs] (their order is the chain's input order) and saving one
  /// file named [name] (the extension comes from the chain's output).
  const QuickToolJob({required this.inputs, required this.name, required this.chain, this.refine});

  /// A job making one file from the photo at [index].
  factory QuickToolJob.single(
    int index, {
    required String name,
    required ImageChain Function(ImageFileInfo info) chain,
    Future<ImageChain> Function(ImageFileInfo info, QuickMeasure measure)? refine,
  }) =>
      QuickToolJob(
        inputs: [index],
        name: name,
        chain: (infos) => chain(infos.first),
        refine: refine == null ? null : (infos, measure) => refine(infos.first, measure),
      );

  /// Indexes of the run's photos this job reads, in the chain's input order.
  final List<int> inputs;

  /// The new file's name without its extension ("beach", "beach resized").
  final String name;

  /// The chain, given what each input says about itself; its output must be set.
  final ImageChain Function(List<ImageFileInfo> infos) chain;

  /// Picks the chain saved instead of [chain] by trying candidates first (the best quality that
  /// fits a file size): each one it [QuickMeasure]s is encoded at full size in memory.
  final Future<ImageChain> Function(List<ImageFileInfo> infos, QuickMeasure measure)? refine;
}

/// The size in bytes of [candidate]'s file, encoded over the job's inputs.
typedef QuickMeasure = Future<int> Function(ImageChain candidate);

/// A file a run made.
@immutable
final class QuickToolOutput {
  /// The file at [path], named [name], of [bytes] in [format], made from the photos at [inputs].
  const QuickToolOutput({required this.path, required this.name, required this.format, required this.bytes, required this.inputs, required this.inputBytes});

  /// Where it is (the run's folder).
  final String path;

  /// Its name, with the extension.
  final String name;

  /// Its format.
  final ImageFileFormat format;

  /// Its size.
  final int bytes;

  /// Indexes of the photos it was made from.
  final List<int> inputs;

  /// The size of those photos together.
  final int inputBytes;

  /// The MIME type.
  String get mime => _formatOf(format)?.mime ?? 'application/octet-stream';
}

/// A job that failed.
@immutable
final class QuickToolFailure {
  /// [inputs] couldn't be made into a file, because of [code].
  const QuickToolFailure({required this.inputs, required this.code});

  /// Indexes of the photos the job read.
  final List<int> inputs;

  /// Why (the engine's code; [ImageErrorCode.fault] for anything unexpected).
  final ImageErrorCode code;

  /// The reason, for people.
  String get reason => quickToolFailureReason(code);
}

/// What a run did.
@immutable
final class QuickToolRunResult {
  /// The files made, the jobs that failed, and whether it was cancelled (nothing is kept then).
  const QuickToolRunResult({this.outputs = const [], this.failures = const [], this.cancelled = false});

  /// The files made, in job order.
  final List<QuickToolOutput> outputs;

  /// The jobs that failed.
  final List<QuickToolFailure> failures;

  /// Whether the run was cancelled.
  final bool cancelled;

  /// The photos' size together (each photo counted once).
  int get inputBytes => outputs.fold(0, (sum, o) => sum + o.inputBytes);

  /// The new files' size together.
  int get outputBytes => outputs.fold(0, (sum, o) => sum + o.bytes);
}

/// How far a run is.
@immutable
final class QuickToolProgress {
  /// [done] of [total] jobs finished, the running one [current] done (0 to 1).
  const QuickToolProgress(this.done, this.total, [this.current = 0]);

  /// Jobs finished.
  final int done;

  /// Jobs in the run.
  final int total;

  /// The running job's share done.
  final double current;

  /// The whole run's share done, 0 to 1.
  double get fraction => total == 0 ? 1 : ((done + current.clamp(0.0, 1.0)) / total).clamp(0.0, 1.0);
}

/// The reason for people of a failure [code].
String quickToolFailureReason(ImageErrorCode code) => switch (code) {
      ImageErrorCode.invalid => 'The file is damaged or isn’t a photo.',
      ImageErrorCode.unsupported => 'This format can’t be read or saved here.',
      ImageErrorCode.tooLarge => 'The photo is too large.',
      ImageErrorCode.io => 'The file couldn’t be read or written.',
      ImageErrorCode.platform => 'The system couldn’t process it.',
      _ => 'Something went wrong.',
    };

/// Runs [jobs] over [photos] into new files in [directory], one job at a time.
final class QuickToolRun {
  /// A run on [engine]; [directory] must exist and be empty of the jobs' names.
  QuickToolRun({required this.engine, required this.photos, required this.jobs, required this.directory});

  /// The engine.
  final ImageEngine engine;

  /// The photos the jobs read.
  final List<QuickToolInput> photos;

  /// The files to make.
  final List<QuickToolJob> jobs;

  /// Where the new files go.
  final String directory;

  ImageTask? _task;
  bool _cancelled = false;


  /// Stops the running job and the rest; [run] then ends cancelled.
  void cancel() {
    _cancelled = true;
    _task?.cancel();
  }

  /// Runs every job, reporting through [onProgress]. On cancel the files made so far are deleted.
  Future<QuickToolRunResult> run({void Function(QuickToolProgress progress)? onProgress}) async {
    final outputs = <QuickToolOutput>[];
    final failures = <QuickToolFailure>[];
    final taken = <String>{};
    final counted = <int>{};
    onProgress?.call(QuickToolProgress(0, jobs.length));
    for (var i = 0; i < jobs.length && !_cancelled; i++) {
      final job = jobs[i];
      final sources = <ImageSource>[];
      final task = _task = ImageTask();
      final listening = task.progress.listen((p) => onProgress?.call(QuickToolProgress(i, jobs.length, p)));
      try {
        for (final index in job.inputs) {
          sources.add(await engine.open(photos[index].path));
          if (_cancelled) break;
        }
        if (_cancelled) break;
        final infos = [for (final s in sources) s.info];
        var chain = job.chain(infos);
        if (job.refine case final refine?) {
          chain = await refine(infos, (candidate) async => (await engine.encode(candidate, sources, task: task)).length);
          if (_cancelled) break;
        }
        final output = chain.output;
        if (output == null) throw const ImageEngineException(ImageErrorCode.chain, 'a job without an output');
        final format = _formatOf(output.format);
        final name = quickToolUniqueNames([...taken, '${job.name}.${format?.extension ?? output.format.name}']).last;
        taken.add(name.toLowerCase());
        final path = '$directory${Platform.pathSeparator}$name';
        await engine.save(chain, sources, path, task: task);
        var inputBytes = 0;
        for (var k = 0; k < job.inputs.length; k++) {
          if (counted.add(job.inputs[k])) inputBytes += sources[k].info.bytes;
        }
        outputs.add(QuickToolOutput(
          path: path,
          name: name,
          format: output.format,
          bytes: _sizeOf(path),
          inputs: job.inputs,
          inputBytes: inputBytes,
        ));
      } on ImageEngineException catch (e) {
        if (e.code == ImageErrorCode.cancelled || _cancelled) break;
        failures.add(QuickToolFailure(inputs: job.inputs, code: e.code));
      } on Object {
        if (_cancelled) break;
        failures.add(QuickToolFailure(inputs: job.inputs, code: ImageErrorCode.fault));
      } finally {
        // Not awaited: nothing waits on it, and inside a widget test's fake clock it never completes.
        unawaited(listening.cancel());
        task.detach();
        for (final s in sources) {
          engine.close(s);
        }
      }
      onProgress?.call(QuickToolProgress(i + 1, jobs.length));
    }
    _task = null;
    if (_cancelled) {
      for (final o in outputs) {
        _delete(o.path);
      }
      return const QuickToolRunResult(cancelled: true);
    }
    return QuickToolRunResult(outputs: outputs, failures: failures);
  }
}

QuickOutputFormat? _formatOf(ImageFileFormat format) {
  for (final f in QuickOutputFormat.values) {
    if (f.engine == format) return f;
  }
  return null;
}

// The file steps are synchronous: one stat or unlink per file, and widget tests run them inside
// their fake clock, where asynchronous file calls never finish.
int _sizeOf(String path) {
  try {
    return File(path).lengthSync();
  } on FileSystemException {
    return 0;
  }
}

void _delete(String path) {
  try {
    File(path).deleteSync();
  } on FileSystemException {
    // Already gone.
  }
}
