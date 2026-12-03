// A Speaker care run plays its steps in order, raises the volume for a clean and puts it back,
// keeps the screen awake only while it runs, pauses when the app is hidden or a call takes the
// audio, and resumes where it stopped.
import 'package:dovo_features/src/more/tools/speaker_care/speaker_care_controller.dart';
import 'package:dovo_features/src/more/tools/speaker_care/speaker_care_programs.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'speaker_care_fakes.dart';

CareProgram _program(CareProgramId id) => [...careCleans, ...careTests].firstWhere((p) => p.id == id);

void main() {
  late FakeSpeakerCarePort port;
  late FakeSystemPort system;
  late List<CareRunPhase> ended;

  CareRunner runner(CareProgramId id) => CareRunner(
        program: _program(id),
        port: port,
        system: system,
        onEnded: (run) => ended.add(run.phase),
      );

  setUp(() {
    port = FakeSpeakerCarePort();
    system = FakeSystemPort(volume: 0.4);
    ended = [];
  });

  testWidgets('a clean plays every sound, raises the volume and puts it back', (tester) async {
    final run = runner(CareProgramId.waterEject);
    await run.start();
    await tester.pump();
    expect(run.phase, CareRunPhase.running);
    expect(system.volume, CareLimits.cleaningVolume);
    expect(port.awake, [true]);
    expect(run.line, 'Pushing water out');

    await tester.pump(const Duration(seconds: 21));
    expect(run.line, 'Resting the speaker');
    expect(run.remaining, lessThan(const Duration(seconds: 40)));

    await tester.pump(const Duration(seconds: 45));
    await tester.pump();
    expect(run.phase, CareRunPhase.done);
    expect(run.progress, 1);
    expect(run.line, 'Done');
    expect(port.played.map((p) => p.sound), [
      for (final step in _program(CareProgramId.waterEject).steps)
        if (step.sound != null) step.sound,
    ]);
    expect(port.played.every((p) => p.route == CareOutput.speaker), isTrue);
    expect(system.volume, 0.4, reason: 'the earlier volume comes back');
    expect(port.awake, [true, false]);
    expect(port.releases, 1);
    expect(ended, [CareRunPhase.done]);
    expect(run.played, greaterThanOrEqualTo(const Duration(seconds: 49)));
    run.dispose();
  });

  testWidgets('a test leaves the volume as it is', (tester) async {
    final run = runner(CareProgramId.speakerTest);
    await run.start();
    await tester.pump(const Duration(seconds: 7));
    await tester.pump();
    expect(run.phase, CareRunPhase.done);
    expect(system.sets, isEmpty);
    expect(port.played.map((p) => p.sound.f0), [220, 1000, 4000]);
    run.dispose();
  });

  testWidgets('hiding the app pauses; resume picks up mid-sound', (tester) async {
    final run = runner(CareProgramId.waterEject);
    await run.start();
    await tester.pump(const Duration(seconds: 8));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    await tester.pump();
    expect(run.phase, CareRunPhase.paused);
    expect(run.line, 'Paused');
    expect(port.stops, 1);
    expect(system.volume, 0.4, reason: 'the volume comes back while paused');
    expect(port.awake.last, isFalse);
    final elapsed = run.elapsed;

    await tester.pump(const Duration(seconds: 30));
    expect(run.elapsed, elapsed, reason: 'the clock stands still while paused');
    expect(port.played, hasLength(1));

    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await run.resume();
    await tester.pump();
    expect(run.phase, CareRunPhase.running);
    expect(system.volume, CareLimits.cleaningVolume);
    expect(port.played, hasLength(2));
    expect(port.played.last.sound, port.played.first.sound);
    expect(port.played.last.offset, greaterThanOrEqualTo(const Duration(seconds: 7)));

    await tester.pump(const Duration(seconds: 60));
    await tester.pump();
    expect(run.phase, CareRunPhase.done);
    expect(system.volume, 0.4);
    run.dispose();
  });

  testWidgets('a call taking the audio pauses the run', (tester) async {
    final run = runner(CareProgramId.dustRemoval);
    await run.start();
    await tester.pump(const Duration(seconds: 3));
    port.interrupt();
    await tester.pump();
    expect(run.phase, CareRunPhase.paused);
    await run.stop();
    expect(run.phase, CareRunPhase.stopped);
    expect(ended, [CareRunPhase.stopped]);
    run.dispose();
  });

  testWidgets('a pause during a rest resumes the rest, not the sound', (tester) async {
    final run = runner(CareProgramId.waterEject);
    await run.start();
    await tester.pump(const Duration(seconds: 22));
    expect(run.line, 'Resting the speaker');
    await run.pause();
    await run.resume();
    await tester.pump(const Duration(milliseconds: 3500));
    expect(port.played, hasLength(2), reason: 'the second sound starts once the rest is over');
    expect(port.played.last.offset, Duration.zero);
    await run.stop();
    run.dispose();
  });

  testWidgets('stop ends at once and puts everything back', (tester) async {
    final run = runner(CareProgramId.deepClean);
    await run.start();
    await tester.pump(const Duration(seconds: 12));
    await run.stop();
    await tester.pump();
    expect(run.phase, CareRunPhase.stopped);
    expect(run.line, 'Stopped');
    expect(port.busy, isFalse);
    expect(system.volume, 0.4);
    expect(port.awake.last, isFalse);
    expect(ended, [CareRunPhase.stopped]);
    expect(run.played, greaterThanOrEqualTo(CareLimits.cooldownThreshold));
    await tester.pump(const Duration(minutes: 4));
    expect(port.played, hasLength(1), reason: 'nothing more plays after Stop');
    run.dispose();
  });

  testWidgets('a sound that cannot play fails the run', (tester) async {
    port.playFails = true;
    final run = runner(CareProgramId.speakerTest);
    await run.start();
    await tester.pump();
    expect(run.phase, CareRunPhase.failed);
    expect(run.line, "Couldn't play the sound");
    expect(ended, [CareRunPhase.failed]);
    run.dispose();
  });

  testWidgets('unplugging headphones pauses the headphone test', (tester) async {
    port.headphones = true;
    final run = runner(CareProgramId.headphoneTest);
    await run.start();
    await tester.pump(const Duration(seconds: 1));
    expect(port.played.single.route, CareOutput.current);
    port.connectHeadphones(false);
    await tester.pump();
    expect(run.phase, CareRunPhase.paused);
    await run.stop();
    run.dispose();
  });

  testWidgets('disposing a running run stops it', (tester) async {
    final run = runner(CareProgramId.waterEject);
    await run.start();
    await tester.pump(const Duration(seconds: 2));
    run.dispose();
    await tester.pump();
    expect(port.busy, isFalse);
    expect(system.volume, 0.4);
    await tester.pump(const Duration(minutes: 2));
  });
}
