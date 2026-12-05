// Speaker care's sheets: the running sheet of a clean or a test (a progress ring, the current step,
// the time left and one Stop button), the microphone test, Auto check and the tone generator.

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../../../player/player_system_port.dart';
import 'speaker_care_controller.dart';
import 'speaker_care_port.dart';
import 'speaker_care_programs.dart';

/// Keys for tests.
abstract final class SpeakerCareSheetKeys {
  static const step = ValueKey('speaker-care-step');
  static const timeLeft = ValueKey('speaker-care-time-left');
  static const volume = ValueKey('speaker-care-volume');
  static const score = ValueKey('speaker-care-score');
  static const frequency = ValueKey('speaker-care-frequency');
}

/// The one note under a running program's step: how to hold the phone and, for a clean, that the
/// volume is set for it, as one wrapping paragraph; null when there is nothing to say.
String? careRunNote(CareProgram program) {
  final tip = program.tip;
  if (!program.cleans) return tip;
  const volume = 'Volume is set for cleaning and restored when done.';
  return tip == null ? volume : '$tip. $volume';
}

const String careHearingNote = 'High tones can be unpleasant. Keep the phone away from your ears.';
const String _micDenied = 'Allow the microphone for Dovo in Settings to use this';

Widget _note(String text, {Key? key}) => Text(
      text,
      key: key,
      textAlign: TextAlign.center,
      style: DovoTextStyles.caption.copyWith(fontSize: 13, height: 1.4),
    );

Widget _line(String text) => Text(
      text,
      key: SpeakerCareSheetKeys.step,
      textAlign: TextAlign.center,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: DovoTextStyles.rowTitle,
    );

const _gap = SizedBox(height: DovoSpacing.md);

/// Two buttons side by side, each half the width.
Widget _pair(Widget first, Widget second) => Row(
      children: [
        Expanded(child: first),
        const SizedBox(width: DovoSpacing.sm),
        Expanded(child: second),
      ],
    );

// The running sheet.

Future<void> showCareRunSheet(BuildContext context, CareProgram program) =>
    showDovoSheet<void>(context, title: program.title, isScrollControlled: false, builder: (_) => CareRunSheet(program: program));

class CareRunSheet extends ConsumerStatefulWidget {
  const CareRunSheet({super.key, required this.program});

  final CareProgram program;

  @override
  ConsumerState<CareRunSheet> createState() => _CareRunSheetState();
}

class _CareRunSheetState extends ConsumerState<CareRunSheet> {
  late final CareRunner _runner;
  StreamSubscription<CareRoute>? _routes;

  CareProgram get _program => widget.program;

  @override
  void initState() {
    super.initState();
    final port = ref.read(speakerCarePortProvider)!;
    final cooldown = ref.read(speakerCareCooldownProvider.notifier);
    final records = ref.read(speakerCareRecordsProvider.notifier);
    _runner = CareRunner(
      program: _program,
      port: port,
      system: ref.read(playerSystemPortProvider),
      onEnded: (run) {
        if (!_program.cleans) return;
        if (run.played >= CareLimits.cooldownThreshold) cooldown.rest(_program.cooldown);
        if (run.phase == CareRunPhase.done) unawaited(records.cleaned());
      },
    )..addListener(_changed);
    if (_program.needsHeadphones) {
      _routes = port.routeChanges.listen((route) {
        if (route.headphones) _startOnce();
      });
      port.route().then((route) {
        if (route.headphones) _startOnce();
      });
    } else {
      _startOnce();
    }
  }

  void _startOnce() {
    if (mounted && _runner.phase == CareRunPhase.waiting) unawaited(_runner.start());
  }

  void _changed() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _routes?.cancel();
    _runner
      ..removeListener(_changed)
      ..dispose();
    super.dispose();
  }

  void _close() => Navigator.of(context).maybePop();

  @override
  Widget build(BuildContext context) {
    final runner = _runner;
    // The controls stay pinned under the run (DovoSheetBody).
    return DovoSheetBody(
      actions: [
        switch (runner.phase) {
          CareRunPhase.running => DovoButton.destructive(label: 'Stop', expand: true, onPressed: runner.stop),
          CareRunPhase.paused => _pair(
              DovoButton.primary(label: 'Resume', expand: true, onPressed: runner.resume),
              DovoButton.destructive(label: 'Stop', expand: true, onPressed: runner.stop),
            ),
          CareRunPhase.waiting => DovoButton.secondary(label: 'Cancel', expand: true, onPressed: _close),
          CareRunPhase.done || CareRunPhase.stopped || CareRunPhase.failed =>
            DovoButton.primary(label: 'Done', expand: true, onPressed: _close),
        },
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_program.highTones) ...[_note(careHearingNote), _gap],
          Center(
            child: CareProgressRing(
              progress: runner.progress,
              child: _TimeLeft(runner.remaining),
            ),
          ),
          _gap,
          _line(runner.line),
          if (careRunNote(_program) case final note?) ...[const SizedBox(height: DovoSpacing.xs), _note(note)],
          // A test sets its own volume: the row is a control, so it gets room.
          if (!_program.cleans) ...[
            const SizedBox(height: DovoSpacing.lg),
            const CareVolumeRow(),
          ],
        ],
      ),
    );
  }
}

class _TimeLeft extends StatelessWidget {
  const _TimeLeft(this.remaining);

  final Duration remaining;

  @override
  Widget build(BuildContext context) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            formatCareTime(remaining),
            key: SpeakerCareSheetKeys.timeLeft,
            style: DovoTextStyles.largeTitle.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
          ),
          Text('left', style: DovoTextStyles.caption),
        ],
      );
}

/// A ring that fills clockwise from the top in the brand gradient.
class CareProgressRing extends StatelessWidget {
  const CareProgressRing({super.key, required this.progress, required this.child, this.size = 176});

  final double progress;
  final Widget child;
  final double size;

  @override
  Widget build(BuildContext context) => Semantics(
        value: '${(progress.clamp(0.0, 1.0) * 100).round()}%',
        child: SizedBox.square(
          dimension: size,
          child: CustomPaint(painter: _RingPainter(progress.clamp(0.0, 1.0)), child: Center(child: child)),
        ),
      );
}

class _RingPainter extends CustomPainter {
  const _RingPainter(this.progress);

  final double progress;

  static const double _stroke = 10;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    final ring = rect.deflate(_stroke / 2);
    canvas.drawArc(
      ring,
      0,
      2 * math.pi,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = _stroke
        ..color = DovoColors.trackBackground,
    );
    if (progress <= 0) return;
    canvas.drawArc(
      ring,
      -math.pi / 2,
      2 * math.pi * progress,
      false,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = _stroke
        ..strokeCap = StrokeCap.round
        ..shader = const SweepGradient(
          colors: DovoEmptyArtPainter.brandGradient,
          stops: DovoEmptyArtPainter.brandStops,
          transform: GradientRotation(-math.pi / 2),
        ).createShader(rect),
    );
  }

  @override
  bool shouldRepaint(_RingPainter old) => old.progress != progress;
}

/// The phone's volume, for the tests (a clean sets its own).
class CareVolumeRow extends ConsumerStatefulWidget {
  const CareVolumeRow({super.key});

  @override
  ConsumerState<CareVolumeRow> createState() => _CareVolumeRowState();
}

class _CareVolumeRowState extends ConsumerState<CareVolumeRow> {
  late final PlayerSystemPort _system;
  StreamSubscription<double>? _changes;
  double? _volume;

  @override
  void initState() {
    super.initState();
    _system = ref.read(playerSystemPortProvider);
    if (!_system.supportsSystemVolume) return;
    _system.systemVolume().then((value) {
      if (mounted && value != null) setState(() => _volume = value);
    });
    _changes = _system.systemVolumes.listen((value) {
      if (mounted) setState(() => _volume = value);
    });
  }

  @override
  void dispose() {
    _changes?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final volume = _volume;
    if (volume == null) return const SizedBox.shrink();
    return Row(
      key: SpeakerCareSheetKeys.volume,
      children: [
        const DovoIcon(DovoIcons.volumeLow, size: 20, color: DovoColors.textSecondary),
        const SizedBox(width: DovoSpacing.sm),
        Expanded(
          child: DovoSlider(
            value: volume,
            semanticLabel: 'Volume',
            semanticFormatter: (v) => '${(v * 100).round()}%',
            onChanged: (value) {
              setState(() => _volume = value);
              unawaited(_system.setSystemVolume(value));
            },
          ),
        ),
        const SizedBox(width: DovoSpacing.sm),
        const DovoIcon(DovoIcons.volumeHigh, size: 20, color: DovoColors.textSecondary),
      ],
    );
  }
}

// The microphone test.

Future<void> showMicTestSheet(BuildContext context) =>
    showDovoSheet<void>(context, title: 'Microphone test', isScrollControlled: false, builder: (_) => const MicTestSheet());

enum _MicPhase { ready, recording, playing, denied }

class MicTestSheet extends ConsumerStatefulWidget {
  const MicTestSheet({super.key});

  /// How long each recording lasts.
  static const Duration recording = Duration(seconds: 4);

  @override
  ConsumerState<MicTestSheet> createState() => _MicTestSheetState();
}

class _MicTestSheetState extends ConsumerState<MicTestSheet> {
  late final SpeakerCarePort _port;
  StreamSubscription<double>? _levels;
  List<String> _mics = const [];
  String _mic = 'bottom';
  _MicPhase _phase = _MicPhase.ready;
  double _level = 0;
  String? _path;

  static const Map<String, String> _labels = {'bottom': 'Bottom', 'front': 'Front', 'back': 'Back'};

  @override
  void initState() {
    super.initState();
    _port = ref.read(speakerCarePortProvider)!;
    _port.microphones().then((mics) {
      if (!mounted || mics.isEmpty) return;
      setState(() {
        _mics = mics;
        _mic = mics.first;
      });
    });
    _levels = _port.micLevels.listen((level) {
      if (mounted && _phase == _MicPhase.recording) setState(() => _level = level);
    });
  }

  @override
  void dispose() {
    _levels?.cancel();
    if (_phase == _MicPhase.recording || _phase == _MicPhase.playing) unawaited(_port.stop());
    unawaited(_port.release());
    super.dispose();
  }

  void _set(_MicPhase phase) {
    if (mounted) setState(() => _phase = phase);
  }

  Future<void> _record() async {
    if (!await _port.micPermission()) return _set(_MicPhase.denied);
    _level = 0;
    _set(_MicPhase.recording);
    final path = await _port.record(_mic, MicTestSheet.recording);
    if (!mounted || _phase != _MicPhase.recording) return;
    if (path == null) return _set(_MicPhase.ready);
    _path = path;
    await _playBack();
  }

  Future<void> _playBack() async {
    final path = _path;
    if (path == null) return;
    _set(_MicPhase.playing);
    await _port.playRecording(path);
    if (mounted && _phase == _MicPhase.playing) _set(_MicPhase.ready);
  }

  Future<void> _stop() async {
    _set(_MicPhase.ready);
    await _port.stop();
  }

  @override
  Widget build(BuildContext context) {
    final busy = _phase == _MicPhase.recording || _phase == _MicPhase.playing;
    final line = switch (_phase) {
      _MicPhase.ready => _path == null ? 'Record a few seconds, then hear it back' : 'Play it back, or record again',
      _MicPhase.recording => 'Recording · speak now',
      _MicPhase.playing => 'Playing back',
      _MicPhase.denied => _micDenied,
    };
    // The controls stay pinned under the test (DovoSheetBody).
    return DovoSheetBody(
      actions: [
        if (busy)
          DovoButton.destructive(label: 'Stop', expand: true, onPressed: _stop)
        else if (_path == null)
          DovoButton.primary(label: 'Record', icon: DovoIcons.mic, expand: true, onPressed: _record)
        else
          _pair(
            DovoButton.primary(label: 'Record', icon: DovoIcons.mic, expand: true, onPressed: _record),
            DovoButton.secondary(label: 'Play back', icon: DovoIcons.play, expand: true, onPressed: _playBack),
          ),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (_mics.length > 1) ...[
            DovoSegmentedControl<String>(
              value: _mic,
              enabled: !busy,
              options: [for (final mic in _mics) DovoOption(value: mic, label: _labels[mic] ?? mic)],
              onChanged: (mic) => setState(() {
                _mic = mic;
                _path = null;
              }),
            ),
            const SizedBox(height: DovoSpacing.lg),
          ],
          DovoProgressBar(value: _phase == _MicPhase.recording ? _level : 0, height: 8, semanticLabel: 'Mic level'),
          _gap,
          _line(line),
        ],
      ),
    );
  }
}

// Auto check.

Future<void> showAutoCheckSheet(BuildContext context) =>
    showDovoSheet<void>(context, title: 'Auto check', isScrollControlled: false, builder: (_) => const AutoCheckSheet());

enum _CheckPhase { ready, measuring, result, denied, failed }

class AutoCheckSheet extends ConsumerStatefulWidget {
  const AutoCheckSheet({super.key});

  /// The system volume while measuring, the same every time so scores compare.
  static const double volume = 0.75;

  @override
  ConsumerState<AutoCheckSheet> createState() => _AutoCheckSheetState();
}

class _AutoCheckSheetState extends ConsumerState<AutoCheckSheet> {
  late final SpeakerCarePort _port;
  late final PlayerSystemPort _system;
  late final CareRecordsNotifier _records;
  _CheckPhase _phase = _CheckPhase.ready;
  CareMeasurement? _measurement;
  int? _score;
  int? _before;
  double? _savedVolume;
  Timer? _ticker;
  Duration _elapsed = Duration.zero;

  /// The sweep plus the silence before it.
  static final Duration _length = autoCheckSweep.duration + const Duration(milliseconds: 800);
  static const Duration _tick = Duration(milliseconds: 100);

  @override
  void initState() {
    super.initState();
    _port = ref.read(speakerCarePortProvider)!;
    _system = ref.read(playerSystemPortProvider);
    _records = ref.read(speakerCareRecordsProvider.notifier);
  }

  @override
  void dispose() {
    _ticker?.cancel();
    if (_phase == _CheckPhase.measuring) unawaited(_port.stop());
    unawaited(_restore());
    unawaited(_port.release());
    super.dispose();
  }

  void _set(_CheckPhase phase) {
    if (mounted) setState(() => _phase = phase);
  }

  Future<void> _restore() async {
    final saved = _savedVolume;
    _savedVolume = null;
    if (saved != null) await _system.setSystemVolume(saved);
  }

  Future<void> _start() async {
    if (!await _port.micPermission()) return _set(_CheckPhase.denied);
    _elapsed = Duration.zero;
    _set(_CheckPhase.measuring);
    _ticker = Timer.periodic(_tick, (_) {
      if (_elapsed < _length && mounted) setState(() => _elapsed += _tick);
    });
    _savedVolume = await _system.systemVolume();
    await _system.setSystemVolume(AutoCheckSheet.volume);
    await _port.keepAwake(true);
    final measurement = await _port.measure(autoCheckSweep);
    _ticker?.cancel();
    await _port.keepAwake(false);
    await _restore();
    if (!mounted || _phase != _CheckPhase.measuring) return;
    if (measurement == null) return _set(_CheckPhase.failed);
    final score = autoCheckScore(measurement);
    final before = (ref.read(speakerCareRecordsProvider).value ?? const CareRecords()).score;
    await _records.scored(score);
    if (!mounted) return;
    setState(() {
      _measurement = measurement;
      _score = score;
      _before = before;
      _phase = _CheckPhase.result;
    });
  }

  Future<void> _stop() async {
    _ticker?.cancel();
    _set(_CheckPhase.ready);
    await _port.stop();
  }

  void _close() => Navigator.of(context).maybePop();

  @override
  Widget build(BuildContext context) {
    // The phase's button stays pinned under it (DovoSheetBody).
    return DovoSheetBody(
      actions: [
        switch (_phase) {
          _CheckPhase.ready || _CheckPhase.denied || _CheckPhase.failed =>
            DovoButton.primary(label: 'Start', expand: true, onPressed: _start),
          _CheckPhase.measuring => DovoButton.destructive(label: 'Stop', expand: true, onPressed: _stop),
          _CheckPhase.result => _pair(
              DovoButton.secondary(label: 'Check again', expand: true, onPressed: _start),
              DovoButton.primary(label: 'Done', expand: true, onPressed: _close),
            ),
        },
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: switch (_phase) {
          _CheckPhase.ready || _CheckPhase.denied || _CheckPhase.failed => [
              _note('Plays a short sweep while the mic listens, then scores how clearly it came through. '
                  'Run it before and after a clean to compare.'),
              if (_phase != _CheckPhase.ready) ...[
                const SizedBox(height: DovoSpacing.xs),
                _line(_phase == _CheckPhase.denied ? _micDenied : "Couldn't measure the speaker. Try again"),
              ],
            ],
          _CheckPhase.measuring => [
              Center(
                child: CareProgressRing(
                  progress: _elapsed.inMilliseconds / _length.inMilliseconds,
                  child: _TimeLeft(_length - _elapsed),
                ),
              ),
              _gap,
              _line('Listening · keep the room quiet'),
            ],
          _CheckPhase.result => [
              Center(
                child: Text('${_score!}', key: SpeakerCareSheetKeys.score, style: DovoTextStyles.largeTitle.copyWith(fontSize: 48)),
              ),
              _note(_before == null ? 'Auto check score out of 100' : _compare(_before!, _score!)),
              _gap,
              SizedBox(height: 120, child: CareResponseGraph(_measurement!)),
              const SizedBox(height: DovoSpacing.xs),
              _note('Low to high · height is how far above the room the mic heard it'),
            ],
        },
      ),
    );
  }
}

/// "Before 61 · now 74 (+13)".
String _compare(int before, int now) {
  final change = now - before;
  final sign = change > 0 ? '+' : change < 0 ? '−' : '±';
  return 'Before $before · now $now ($sign${change.abs()})';
}

/// Auto check's bands as a line, low to high, over a faint floor.
class CareResponseGraph extends StatelessWidget {
  const CareResponseGraph(this.measurement, {super.key});

  final CareMeasurement measurement;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
        child: CustomPaint(painter: _GraphPainter(measurement), size: Size.infinite),
      );
}

class _GraphPainter extends CustomPainter {
  const _GraphPainter(this.measurement);

  final CareMeasurement measurement;

  /// The top of the graph: this far above the room.
  static const double _range = 48;

  @override
  void paint(Canvas canvas, Size size) {
    final bands = measurement.bands;
    canvas.drawLine(
      Offset(0, size.height - 0.5),
      Offset(size.width, size.height - 0.5),
      Paint()
        ..color = DovoColors.trackBackground
        ..strokeWidth = 1,
    );
    if (bands.length < 2) return;
    final path = Path();
    for (var i = 0; i < bands.length; i++) {
      final above = (bands[i].db - measurement.noiseDb).clamp(0.0, _range);
      final x = size.width * i / (bands.length - 1);
      final y = size.height - 4 - (size.height - 8) * above / _range;
      i == 0 ? path.moveTo(x, y) : path.lineTo(x, y);
    }
    canvas.drawPath(
      path,
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 2.5
        ..strokeJoin = StrokeJoin.round
        ..strokeCap = StrokeCap.round
        ..shader = const LinearGradient(colors: DovoEmptyArtPainter.brandGradient, stops: DovoEmptyArtPainter.brandStops)
            .createShader(Offset.zero & size),
    );
  }

  @override
  bool shouldRepaint(_GraphPainter old) => old.measurement != measurement;
}

// The tone generator.

Future<void> showToneSheet(BuildContext context) =>
    showDovoSheet<void>(context, title: 'Tone generator', isScrollControlled: false, builder: (_) => const ToneSheet());

/// The slider's position (0–1) for [hz], evenly in octaves from 20 Hz to 20 kHz, and back.
double tonePosition(double hz) => math.log(hz / 20) / math.log(1000);
double toneHz(double position) => 20 * math.pow(1000, position.clamp(0.0, 1.0)).toDouble();

/// "440 Hz", "1.00 kHz", "12.5 kHz".
String formatToneHz(double hz) {
  if (hz < 1000) return '${hz.round()} Hz';
  return '${(hz / 1000).toStringAsFixed(hz < 10000 ? 2 : 1)} kHz';
}

class ToneSheet extends ConsumerStatefulWidget {
  const ToneSheet({super.key});

  static const List<double> presets = [100, 440, 1000, 10000];

  @override
  ConsumerState<ToneSheet> createState() => _ToneSheetState();
}

class _ToneSheetState extends ConsumerState<ToneSheet> {
  late final SpeakerCarePort _port;
  double _hz = 440;
  bool _playing = false;
  int _session = 0;
  Timer? _retune;

  @override
  void initState() {
    super.initState();
    _port = ref.read(speakerCarePortProvider)!;
  }

  @override
  void dispose() {
    _retune?.cancel();
    _session++;
    if (_playing) unawaited(_port.stop());
    unawaited(_port.release());
    super.dispose();
  }

  Future<void> _play() async {
    final session = ++_session;
    setState(() => _playing = true);
    await _port.keepAwake(true);
    await _port.play(generatorTone(_hz), route: CareOutput.speaker);
    if (session != _session || !mounted) return;
    await _port.keepAwake(false);
    setState(() => _playing = false);
  }

  Future<void> _stop() async {
    _session++;
    _retune?.cancel();
    setState(() => _playing = false);
    await _port.stop();
    await _port.keepAwake(false);
  }

  void _tune(double hz) {
    setState(() => _hz = hz);
    if (!_playing) return;
    _retune?.cancel();
    _retune = Timer(const Duration(milliseconds: 150), () {
      if (mounted && _playing) unawaited(_play());
    });
  }

  @override
  Widget build(BuildContext context) {
    // Play or Stop stays pinned under the controls (DovoSheetBody).
    return DovoSheetBody(
      actions: [
        _playing
            ? DovoButton.destructive(label: 'Stop', icon: DovoIcons.stop, expand: true, onPressed: _stop)
            : DovoButton.primary(label: 'Play', icon: DovoIcons.play, expand: true, onPressed: _play),
      ],
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Center(
            child: Text(
              formatToneHz(_hz),
              key: SpeakerCareSheetKeys.frequency,
              style: DovoTextStyles.largeTitle.copyWith(fontFeatures: const [FontFeature.tabularFigures()]),
            ),
          ),
          const SizedBox(height: DovoSpacing.sm),
          DovoSlider(
            value: tonePosition(_hz),
            semanticLabel: 'Frequency',
            semanticFormatter: (v) => formatToneHz(toneHz(v)),
            onChanged: (position) => _tune(toneHz(position)),
          ),
          const SizedBox(height: DovoSpacing.sm),
          DovoSegmentedControl<double>(
            // No tab is chosen while the slider is between the presets.
            value: ToneSheet.presets.firstWhere((preset) => (_hz - preset).abs() < 0.5, orElse: () => -1),
            options: [for (final preset in ToneSheet.presets) DovoOption(value: preset, label: formatToneHz(preset))],
            onChanged: _tune,
          ),
          const SizedBox(height: DovoSpacing.lg),
          const CareVolumeRow(),
          _gap,
          _note(_hz > CareLimits.highToneHz ? careHearingNote : 'Plays through the speaker and stops by itself after a minute'),
        ],
      ),
    );
  }
}
