// OWNER: AIS-17
//
// The transcript with 3,000 lines (AI_STUDIO_PLAN §4.3 U11): rows are built lazily and recycled,
// scroll frames stay near a 60-line baseline (8 ms with DV_PERF_STRICT=1 on a quiet dev Mac, as
// UX-31's cue list; the device budget is QA's), the line under the playhead is followed while
// playing, scrolling by hand pauses following and the Follow chip resumes it.

import 'dart:io' show Platform;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:danaview_editor/src/editor/panels/transcript/transcript_view.dart';

import '../../support/support.dart';
import 'transcript_rig.dart';

Finder get _rows => find.byWidgetPredicate((w) {
      final k = w.key;
      return k is ValueKey<String> && k.value.startsWith('transcript.row.');
    });

/// DV_PERF_STRICT=1 gates the absolute 8 ms frame budget (dev Mac); otherwise frames are compared
/// with the same-run baseline.
final bool _perfStrict = Platform.environment['DV_PERF_STRICT'] == '1';

/// How many times the 60-line baseline frame the 3,000-line frames may take (median and average).
const double _baselineRatio = 3;

/// Slack (ms) added to the ratio limit, for sub-millisecond baselines.
const double _baselineSlackMs = 2;

Future<int> _frame(WidgetTester tester, ScrollPosition position, double delta) async {
  final sw = Stopwatch()..start();
  position.jumpTo((position.pixels + delta).clamp(0, position.maxScrollExtent));
  await tester.pump();
  sw.stop();
  return sw.elapsedMicroseconds;
}

(double, double) _stats(List<int> times) {
  final sorted = [...times]..sort();
  return (sorted[sorted.length ~/ 2] / 1000, times.reduce((a, b) => a + b) / times.length / 1000);
}

void _expectVisible(WidgetTester tester, Finder row) {
  expect(row, findsOneWidget);
  final view = tester.getRect(key(TranscriptViewKeys.scroll));
  final bar = tester.getRect(key(TranscriptViewKeys.bar));
  final r = tester.getRect(row);
  expect(r.top, greaterThanOrEqualTo(bar.bottom - 0.5), reason: 'below the pinned bar');
  expect(r.bottom, lessThanOrEqualTo(view.bottom + 0.5));
}

void main() {
  tearDown(resetFlags);

  testWidgets('3,000 lines: lazily built rows and scroll frames near a 60-line baseline (8 ms with DV_PERF_STRICT=1)', (tester) async {
    const surface = EditorSurface(Size(390, 844));
    final small = await TranscriptRig.pump(tester, cueCount: 60, surface: surface);
    final p0 = small.scroll;
    expect(p0.maxScrollExtent, greaterThan(400), reason: 'the baseline list scrolls');
    p0.jumpTo(p0.maxScrollExtent / 2);
    await tester.pump();
    for (var i = 0; i < 30; i++) {
      await _frame(tester, p0, i.isEven ? 180 : -180);
    }
    final (baseMedian, baseAverage) = _stats([for (var i = 0; i < 120; i++) await _frame(tester, p0, i.isEven ? 180 : -150)]);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 5));

    final rig = await TranscriptRig.pump(tester, cueCount: 3000, surface: surface);
    expect(rig.cues(Tr.t), hasLength(3000));
    expect(_rows.evaluate().length, inInclusiveRange(1, 40), reason: 'only the visible rows (and the cache extent) are built');
    final position = rig.scroll;
    expect(position.maxScrollExtent, greaterThan(3000 * 60.0), reason: 'every row has its extent');
    for (var i = 0; i < 30; i++) {
      await _frame(tester, position, 220);
    }
    final times = <int>[];
    for (var i = 0; i < 240; i++) {
      times.add(await _frame(tester, position, i < 120 ? 180 : -150));
    }
    times.add(await _frame(tester, position, position.maxScrollExtent * 0.8 - position.pixels));
    final (median, average) = _stats(times);
    debugPrint('transcript scroll: median ${median.toStringAsFixed(2)} ms, average ${average.toStringAsFixed(2)} ms; '
        '60-line baseline median ${baseMedian.toStringAsFixed(2)} ms, average ${baseAverage.toStringAsFixed(2)} ms');
    if (_perfStrict) {
      expect(median, lessThanOrEqualTo(8.0));
      expect(average, lessThanOrEqualTo(8.0));
    } else {
      expect(median, lessThanOrEqualTo(baseMedian * _baselineRatio + _baselineSlackMs));
      expect(average, lessThanOrEqualTo(baseAverage * _baselineRatio + _baselineSlackMs));
    }
    expect(_rows.evaluate().length, inInclusiveRange(1, 40), reason: 'rows are recycled while scrolling');
    await tester.pump(const Duration(seconds: 5));
    resetFlags();
  });

  testWidgets('follow while playing; a hand scroll unfollows; the Follow chip resumes', (tester) async {
    final rig = await TranscriptRig.pump(tester, cueCount: 3000, surface: const EditorSurface(Size(390, 844)));
    await rig.real(() => rig.transport.play());
    expect(rig.playhead.playing.value, isTrue);
    await rig.real(() => rig.playhead.seekExact(frames(45 * 1500 + 5)));
    await tester.pump();
    _expectVisible(tester, key(TranscriptViewKeys.row(Tr.many(1500))));
    expect(key(TranscriptViewKeys.follow), findsNothing);

    // A hand scroll pauses following.
    await tester.drag(key(TranscriptViewKeys.scroll), const Offset(0, -300));
    await tester.pump();
    expect(rig.view.controller.following.value, isFalse);
    expect(key(TranscriptViewKeys.follow), findsOneWidget);
    await rig.real(() => rig.playhead.seekExact(frames(45 * 2500 + 5)));
    await tester.pump();
    expect(key(TranscriptViewKeys.row(Tr.many(2500))), findsNothing, reason: 'not followed');
    expect(rig.view.controller.current.value, 2500);

    await tester.tap(key(TranscriptViewKeys.follow));
    await tester.pump();
    await tester.pump();
    _expectVisible(tester, key(TranscriptViewKeys.row(Tr.many(2500))));
    expect(key(TranscriptViewKeys.follow), findsNothing);
    await rig.real(() => rig.transport.pause());
    await tester.pump(const Duration(seconds: 5));
    resetFlags();
  });
}
