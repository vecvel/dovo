// FramePlanSyncClock: gesture transients reach the engine at most once per display frame; the
// ones within a frame are coalesced and sent when the next frame starts, never after a fixed delay.

import 'package:dovo_editor/src/editor/state/editor_controller.dart';
import 'package:flutter_test/flutter_test.dart';

import 'state_support.dart';

void main() {
  test('a timer fires at the next frame, once, and not after a cancel', () {
    final frames = ManualFrames();
    final clock = FramePlanSyncClock(frames);
    var fired = 0;
    final timer = clock.timer(const Duration(seconds: 10), () => fired++);
    expect(timer.isActive, isTrue);
    expect(fired, 0, reason: 'waits for the frame, not the delay');
    frames.flush();
    expect(fired, 1);
    expect(timer.isActive, isFalse);
    expect(timer.tick, 1);
    frames.flush();
    expect(fired, 1);

    final cancelled = clock.timer(Duration.zero, () => fired++);
    cancelled.cancel();
    frames.flush();
    expect(fired, 1);
    expect(cancelled.isActive, isFalse);
  });

  test('now() moves forward', () async {
    final clock = FramePlanSyncClock(ManualFrames());
    final a = clock.now();
    await Future<void>.delayed(const Duration(milliseconds: 2));
    expect(clock.now(), greaterThan(a));
  });
}
