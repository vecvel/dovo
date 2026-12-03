// Speaker Care's cleans and tests as plain data: each is a list of steps, a sound or a rest, played
// through one output. The limits below keep every sound gentle on the speaker and the ears; the
// native side applies the level and length caps again.

import 'package:flutter/foundation.dart';

/// Where a program plays: the built-in speaker (even with headphones in), the earpiece, or
/// wherever the phone sends sound now (headphones for the headphone test).
enum CareOutput { speaker, earpiece, current }

enum CareWave {
  /// One steady frequency.
  tone,

  /// From [CareSound.f0] to [CareSound.f1], evenly in octaves.
  sweep,

  /// Back and forth between [CareSound.f0] and [CareSound.f1], [CareSound.rate] times a second.
  wobble,

  /// [CareSound.f0] switched on and off [CareSound.rate] times a second.
  pulse,

  /// Pink noise: every octave equally loud.
  noise,
}

enum CareChannel { both, left, right }

abstract final class CareLimits {
  /// The loudest a sound may be (1 is full scale).
  static const double maxLevel = 0.9;

  /// The loudest a sound reaching under [lowToneHz] may be, so the cone isn't pushed hard.
  static const double lowToneLevel = 0.7;
  static const double lowToneHz = 250;

  /// Tones above this get a hearing note.
  static const double highToneHz = 8000;

  /// The longest one sound plays before a rest.
  static const Duration maxBurst = Duration(seconds: 60);

  /// The longest a whole clean may run.
  static const Duration maxClean = Duration(minutes: 3);

  /// How long the speaker rests after a clean before the next one can start.
  static const Duration cooldown = Duration(seconds: 30);
  static const Duration deepCleanCooldown = Duration(seconds: 90);

  /// A clean that played less than this before it was stopped needs no rest.
  static const Duration cooldownThreshold = Duration(seconds: 10);

  /// The system volume during a clean; the earlier volume comes back when it ends.
  static const double cleaningVolume = 1.0;

  /// The tone generator stops itself after this.
  static const Duration toneLimit = Duration(seconds: 60);
}

/// One generated sound.
@immutable
class CareSound {
  const CareSound({
    required this.wave,
    required this.f0,
    double? f1,
    this.rate = 1,
    required this.level,
    this.channel = CareChannel.both,
    required this.duration,
  }) : f1 = f1 ?? f0;

  final CareWave wave;
  final double f0;
  final double f1;
  final double rate;
  final double level;
  final CareChannel channel;
  final Duration duration;

  double get lowestHz => wave == CareWave.noise ? 20 : (f0 < f1 ? f0 : f1);
  double get highestHz => wave == CareWave.noise ? 20000 : (f0 > f1 ? f0 : f1);

  Map<String, Object> toMap() => {
        'kind': wave.name,
        'f0': f0,
        'f1': f1,
        'rate': rate,
        'level': level,
        'channel': channel.name,
        'durationMs': duration.inMilliseconds,
      };
}

/// A sound, or a rest when [sound] is null; [label] is the one line shown while it runs.
@immutable
class CareStep {
  const CareStep.sound(this.label, CareSound this.sound) : duration = null;
  const CareStep.rest(this.label, Duration this.duration) : sound = null;

  final String label;
  final CareSound? sound;
  final Duration? duration;

  Duration get length => sound?.duration ?? duration!;
}

enum CareProgramId {
  waterEject,
  dustRemoval,
  deepClean,
  earpieceClean,
  speakerTest,
  stereoTest,
  earpieceTest,
  frequencySweep,
  loudnessTest,
  headphoneTest,
}

@immutable
class CareProgram {
  const CareProgram({
    required this.id,
    required this.title,
    required this.description,
    required this.output,
    required this.steps,
    this.tip,
    this.cleans = false,
    this.needsHeadphones = false,
  });

  final CareProgramId id;
  final String title;

  /// One line under the title in the list.
  final String description;
  final CareOutput output;
  final List<CareStep> steps;

  /// How to hold the phone, shown while it runs.
  final String? tip;

  /// A clean: the volume goes up for it and the speaker rests afterwards.
  final bool cleans;

  /// Starts only with headphones connected.
  final bool needsHeadphones;

  Duration get duration => steps.fold(Duration.zero, (sum, step) => sum + step.length);

  /// Reaches tones high enough for the hearing note (noise spreads over every octave; it isn't one).
  bool get highTones => steps.any((step) {
        final sound = step.sound;
        return sound != null && sound.wave != CareWave.noise && sound.highestHz > CareLimits.highToneHz;
      });

  Duration get cooldown => id == CareProgramId.deepClean ? CareLimits.deepCleanCooldown : CareLimits.cooldown;
}

const _push = 'Pushing water out';
const _shake = 'Shaking dust loose';
const _rest = 'Resting the speaker';

CareSound _pulse(Duration duration, {double rate = 2}) =>
    CareSound(wave: CareWave.pulse, f0: 165, rate: rate, level: CareLimits.lowToneLevel, duration: duration);

CareSound _waterWobble(Duration duration) =>
    CareSound(wave: CareWave.wobble, f0: 150, f1: 200, rate: 1.5, level: CareLimits.lowToneLevel, duration: duration);

CareSound _dustWobble(Duration duration) =>
    CareSound(wave: CareWave.wobble, f0: 120, f1: 900, rate: 0.5, level: CareLimits.lowToneLevel, duration: duration);

const _s = Duration(seconds: 1);

/// Every clean, in list order.
final List<CareProgram> careCleans = [
  CareProgram(
    id: CareProgramId.waterEject,
    title: 'Water Eject',
    description: 'Low pulses that can push water out',
    output: CareOutput.speaker,
    cleans: true,
    tip: 'Hold the phone with the speaker facing down',
    steps: [
      CareStep.sound(_push, _pulse(_s * 20)),
      CareStep.rest(_rest, _s * 5),
      CareStep.sound(_push, _waterWobble(_s * 20)),
      CareStep.rest(_rest, _s * 5),
      CareStep.sound('Last push', _pulse(_s * 10, rate: 4)),
    ],
  ),
  CareProgram(
    id: CareProgramId.dustRemoval,
    title: 'Dust Removal',
    description: 'Shifting tones that can shake dust loose',
    output: CareOutput.speaker,
    cleans: true,
    tip: 'Hold the phone with the speaker facing down',
    steps: [
      CareStep.sound(_shake, _dustWobble(_s * 20)),
      CareStep.rest(_rest, _s * 5),
      CareStep.sound(
        'Clearing the grille',
        CareSound(wave: CareWave.wobble, f0: 300, f1: 3000, rate: 0.25, level: 0.75, duration: _s * 15),
      ),
    ],
  ),
  CareProgram(
    id: CareProgramId.deepClean,
    title: 'Deep Clean',
    description: 'Water and dust rounds with rests, about 3 minutes',
    output: CareOutput.speaker,
    cleans: true,
    tip: 'Hold the phone with the speaker facing down',
    steps: [
      CareStep.sound(_push, _pulse(_s * 45)),
      CareStep.rest(_rest, _s * 10),
      CareStep.sound(_shake, _dustWobble(_s * 45)),
      CareStep.rest(_rest, _s * 10),
      CareStep.sound(_push, _waterWobble(_s * 40)),
      CareStep.rest(_rest, _s * 10),
      CareStep.sound('Last push', _pulse(_s * 15, rate: 4)),
    ],
  ),
  CareProgram(
    id: CareProgramId.earpieceClean,
    title: 'Earpiece Clean',
    description: 'Gentle pulses through the earpiece',
    output: CareOutput.earpiece,
    cleans: true,
    tip: 'Hold the phone with the earpiece facing down',
    steps: [
      CareStep.sound(_push, _pulse(_s * 15)),
      CareStep.rest(_rest, _s * 5),
      CareStep.sound(
        'Clearing the grille',
        CareSound(wave: CareWave.wobble, f0: 300, f1: 1000, rate: 0.5, level: 0.85, duration: _s * 10),
      ),
    ],
  ),
];

CareSound _tone(double hz, Duration duration, {double level = 0.5, CareChannel channel = CareChannel.both}) =>
    CareSound(wave: CareWave.tone, f0: hz, level: level, channel: channel, duration: duration);

/// Every test that plays on its own, in list order. The mic test, Auto Check and the tone
/// generator have their own sheets.
final List<CareProgram> careTests = [
  CareProgram(
    id: CareProgramId.speakerTest,
    title: 'Speaker Test',
    description: 'A low, a middle and a high tone',
    output: CareOutput.speaker,
    steps: [
      CareStep.sound('Low tone', _tone(220, _s * 2)),
      CareStep.sound('Middle tone', _tone(1000, _s * 2)),
      CareStep.sound('High tone', _tone(4000, _s * 2, level: 0.4)),
    ],
  ),
  CareProgram(
    id: CareProgramId.stereoTest,
    title: 'Stereo Test',
    description: 'Left, then right, then both',
    output: CareOutput.speaker,
    tip: 'Hold the phone sideways',
    steps: [
      CareStep.sound('Left speaker', _tone(600, _s * 3, channel: CareChannel.left)),
      CareStep.sound('Right speaker', _tone(600, _s * 3, channel: CareChannel.right)),
      CareStep.sound('Both speakers', _tone(600, _s * 2)),
    ],
  ),
  CareProgram(
    id: CareProgramId.earpieceTest,
    title: 'Earpiece Test',
    description: 'A tone and a short sweep through the earpiece',
    output: CareOutput.earpiece,
    tip: 'Hold the phone to your ear',
    steps: [
      CareStep.sound('Earpiece tone', _tone(440, _s * 3, level: 0.6)),
      CareStep.sound(
        'Low to high',
        CareSound(wave: CareWave.sweep, f0: 300, f1: 3000, level: 0.6, duration: _s * 4),
      ),
    ],
  ),
  CareProgram(
    id: CareProgramId.frequencySweep,
    title: 'Frequency Sweep',
    description: 'From 20 Hz to 20 kHz, to hear the whole range',
    output: CareOutput.speaker,
    steps: [
      CareStep.sound(
        'Low to high',
        CareSound(wave: CareWave.sweep, f0: 20, f1: 20000, level: 0.5, duration: _s * 20),
      ),
    ],
  ),
  CareProgram(
    id: CareProgramId.loudnessTest,
    title: 'Loudness Test',
    description: 'Noise getting louder; listen for rattles',
    output: CareOutput.speaker,
    steps: [
      for (final (label, level) in const [('Quiet', 0.2), ('Medium', 0.4), ('Loud', 0.55), ('Loudest', 0.7)])
        CareStep.sound(label, CareSound(wave: CareWave.noise, f0: 20, level: level, duration: _s * 3)),
    ],
  ),
  CareProgram(
    id: CareProgramId.headphoneTest,
    title: 'Headphone Test',
    description: 'Left, right and the range of your headphones',
    output: CareOutput.current,
    needsHeadphones: true,
    steps: [
      CareStep.sound('Left ear', _tone(500, const Duration(milliseconds: 2500), level: 0.3, channel: CareChannel.left)),
      CareStep.sound('Right ear', _tone(500, const Duration(milliseconds: 2500), level: 0.3, channel: CareChannel.right)),
      CareStep.sound('Both ears', _tone(500, const Duration(milliseconds: 2500), level: 0.3)),
      CareStep.sound(
        'Low to high',
        CareSound(wave: CareWave.sweep, f0: 40, f1: 16000, level: 0.3, duration: _s * 8),
      ),
    ],
  ),
];

/// The sweep Auto Check plays while the mic listens.
const CareSound autoCheckSweep = CareSound(wave: CareWave.sweep, f0: 150, f1: 12000, level: 0.6, duration: Duration(seconds: 5));

/// The tone generator's sound at [hz]: it stops after [CareLimits.toneLimit].
CareSound generatorTone(double hz, {double level = 0.5}) => CareSound(
      wave: CareWave.tone,
      f0: hz,
      level: hz < CareLimits.lowToneHz ? level.clamp(0.0, CareLimits.lowToneLevel) : level,
      duration: CareLimits.toneLimit,
    );
