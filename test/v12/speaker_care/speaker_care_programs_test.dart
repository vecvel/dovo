// Speaker care's safety limits hold for every clean and test, and its numbers read right.
import 'package:dovo_features/src/more/tools/speaker_care/speaker_care_controller.dart';
import 'package:dovo_features/src/more/tools/speaker_care/speaker_care_port.dart';
import 'package:dovo_features/src/more/tools/speaker_care/speaker_care_programs.dart';
import 'package:dovo_features/src/more/tools/speaker_care/speaker_care_screen.dart';
import 'package:dovo_features/src/more/tools/speaker_care/speaker_care_sheets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final programs = [...careCleans, ...careTests];
  final sounds = [
    for (final program in programs)
      for (final step in program.steps)
        if (step.sound case final sound?) (program: program, sound: sound),
    (program: null, sound: autoCheckSweep),
    (program: null, sound: generatorTone(60)),
    (program: null, sound: generatorTone(18000)),
  ];

  test('no sound is louder than the cap or longer than a burst', () {
    for (final (:program, :sound) in sounds) {
      expect(sound.level, lessThanOrEqualTo(CareLimits.maxLevel), reason: program?.title);
      expect(sound.duration, lessThanOrEqualTo(CareLimits.maxBurst), reason: program?.title);
      expect(sound.duration, greaterThan(Duration.zero));
    }
  });

  test('sounds that reach low frequencies play softer', () {
    for (final (:program, :sound) in sounds) {
      if (sound.wave != CareWave.noise && sound.lowestHz < CareLimits.lowToneHz) {
        expect(sound.level, lessThanOrEqualTo(CareLimits.lowToneLevel), reason: '${program?.title} ${sound.f0} Hz');
      }
    }
  });

  test('every clean stays under three minutes and rests between sounds', () {
    for (final clean in careCleans) {
      expect(clean.cleans, isTrue);
      expect(clean.duration, lessThanOrEqualTo(CareLimits.maxClean), reason: clean.title);
      for (var i = 1; i < clean.steps.length; i++) {
        final back2back = clean.steps[i - 1].sound != null && clean.steps[i].sound != null;
        expect(back2back, isFalse, reason: '${clean.title} plays two sounds without a rest');
      }
    }
    final deep = careCleans.firstWhere((p) => p.id == CareProgramId.deepClean);
    expect(deep.duration, greaterThan(const Duration(minutes: 2)));
    expect(deep.cooldown, CareLimits.deepCleanCooldown);
  });

  test('tests leave the volume alone; high tones carry the hearing note', () {
    expect(careTests.where((p) => p.cleans), isEmpty);
    final high = {for (final p in programs) if (p.highTones) p.id};
    expect(high, {CareProgramId.frequencySweep, CareProgramId.headphoneTest});
    expect(careTests.firstWhere((p) => p.id == CareProgramId.headphoneTest).needsHeadphones, isTrue);
    for (final program in programs) {
      expect(program.output == CareOutput.earpiece,
          program.id == CareProgramId.earpieceClean || program.id == CareProgramId.earpieceTest);
    }
  });

  test('a sound goes to the phone as plain values', () {
    const sound = CareSound(wave: CareWave.wobble, f0: 150, f1: 200, rate: 1.5, level: 0.7, channel: CareChannel.left, duration: Duration(seconds: 20));
    expect(sound.toMap(), {
      'kind': 'wobble',
      'f0': 150.0,
      'f1': 200.0,
      'rate': 1.5,
      'level': 0.7,
      'channel': 'left',
      'durationMs': 20000,
    });
  });

  test('Auto check scores how far the bands stand above the room', () {
    CareMeasurement m(List<double> above) =>
        CareMeasurement(noiseDb: -60, bands: [for (final (i, a) in above.indexed) (hz: 150.0 * (i + 1), db: -60 + a)]);
    expect(autoCheckScore(m([40, 40, 40, 40])), 100);
    expect(autoCheckScore(m([3, 5, 6, 0])), 0);
    expect(autoCheckScore(m([21, 21])), 50);
    expect(autoCheckScore(m([36, 36, 6, 6])), 50, reason: 'a muffled top half loses half the score');
    expect(CareMeasurement.fromMap({'noise': -50.0, 'bands': [[150.0, -20.0], [300, -25]]})!.bands.length, 2);
    expect(CareMeasurement.fromMap({'noise': -50.0, 'bands': []}), isNull);
    expect(CareMeasurement.fromMap(null), isNull);
  });

  test('a running program has one note: the tip, and for a clean the volume in the same paragraph', () {
    CareProgram of(CareProgramId id) => [...careCleans, ...careTests].firstWhere((p) => p.id == id);
    expect(careRunNote(of(CareProgramId.waterEject)),
        'Hold the phone with the speaker facing down. Volume is set for cleaning and restored when done.');
    expect(careRunNote(of(CareProgramId.earpieceClean)),
        'Hold the phone with the earpiece facing down. Volume is set for cleaning and restored when done.');
    expect(careRunNote(of(CareProgramId.stereoTest)), 'Hold the phone sideways', reason: 'a test keeps its tip only');
    expect(careRunNote(of(CareProgramId.speakerTest)), isNull);
  });

  test('times, lengths, tones and the bottom line read plainly', () {
    expect(formatCareTime(const Duration(seconds: 42)), '0:42');
    expect(formatCareTime(const Duration(seconds: 125)), '2:05');
    expect(formatCareTime(const Duration(milliseconds: 100)), '0:01');
    expect(careLengthLabel(const Duration(seconds: 40)), '40 s');
    expect(careLengthLabel(const Duration(seconds: 60)), '1 min');
    expect(careLengthLabel(const Duration(seconds: 175)), '3 min');
    expect(formatToneHz(440), '440 Hz');
    expect(formatToneHz(1000), '1.00 kHz');
    expect(formatToneHz(12500), '12.5 kHz');
    for (final hz in [20.0, 440.0, 1000.0, 20000.0]) {
      expect(toneHz(tonePosition(hz)), closeTo(hz, hz * 1e-9));
    }
    expect(tonePosition(20), 0);
    expect(tonePosition(20000), closeTo(1, 1e-12));

    final now = DateTime(2026, 12, 3, 15);
    expect(careSummary(const CareRecords(), now), 'Not cleaned yet · No Auto check yet');
    expect(careSummary(CareRecords(lastCleaned: DateTime(2026, 12, 3, 9), score: 74), now),
        'Last cleaned today · Auto check score 74');
    expect(careSummary(CareRecords(lastCleaned: DateTime(2026, 12, 2, 23)), now), startsWith('Last cleaned yesterday'));
    expect(careSummary(CareRecords(lastCleaned: DateTime(2026, 11, 30)), now), startsWith('Last cleaned 3 days ago'));
    expect(careSummary(CareRecords(lastCleaned: DateTime(2026, 10, 12)), now), startsWith('Last cleaned 12 Oct ·'));
    expect(careSummary(CareRecords(lastCleaned: DateTime(2025, 10, 12)), now), startsWith('Last cleaned 12 Oct 2025'));
  });
}
