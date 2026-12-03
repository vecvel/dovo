import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import 'test_utils.dart';

void main() {
  for (final surface in surfaces) {
    group('$surface', () {
      testWidgets('buttons never overflow with long labels', (tester) async {
        var taps = 0;
        await pumpKit(
          tester,
          surface,
          SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                for (final variant in DovoButtonVariant.values)
                  for (final size in DovoButtonSize.values)
                    DovoButton(
                      label: longText,
                      variant: variant,
                      size: size,
                      icon: Icons.play_arrow_rounded,
                      trailingIcon: Icons.chevron_right_rounded,
                      onPressed: () => taps++,
                    ),
                DovoButton.primary(label: longText, expand: true, onPressed: () {}),
                const DovoButton.secondary(label: 'Disabled', onPressed: null),
                Row(
                  children: [
                    Expanded(child: DovoButton.tonal(label: longText, icon: Icons.add, onPressed: () {})),
                    const SizedBox(width: 8),
                    Expanded(child: DovoButton.ghost(label: longText, onPressed: () {})),
                  ],
                ),
                SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    children: [
                      DovoButton.primary(label: 'Short', onPressed: () {}),
                      DovoIconButton(icon: Icons.close, onPressed: () {}, tooltip: 'Close'),
                    ],
                  ),
                ),
                Wrap(
                  children: [
                    for (final variant in DovoIconButtonVariant.values)
                      DovoIconButton(icon: Icons.settings, variant: variant, onPressed: () {}),
                    const DovoIconButton(icon: Icons.lock, onPressed: null),
                    DovoIconButton(icon: Icons.push_pin, selected: true, onPressed: () {}),
                  ],
                ),
                const SizedBox(width: 48, child: DovoBadge(longText, icon: Icons.hd)),
                const DovoBadge('4K', solid: true, color: DovoColors.primary),
              ],
            ),
          ),
        );
        expectNoErrors(tester);
        await tester.tap(find.byType(DovoButton).first);
        await tester.pumpAndSettle();
        expect(taps, 1);
        expectNoErrors(tester);
      });

      testWidgets('list tiles and section headers ellipsize long text', (tester) async {
        var tapped = false;
        await pumpKit(
          tester,
          surface,
          ListView(
            children: [
              DovoSectionHeader(
                longText,
                subtitle: longText,
                action: DovoButton.ghost(label: longText, size: DovoButtonSize.sm, onPressed: () {}),
              ),
              DovoListTile(
                title: longText,
                subtitle: longText,
                leading: const DovoTileIcon(Icons.folder_rounded),
                trailing: const DovoBadge('NEW'),
                showChevron: true,
                onTap: () => tapped = true,
              ),
              const DovoListTile(title: longText, subtitle: longText, subtitleMaxLines: 2, dense: true),
              DovoListTile(title: longText, selected: true, onTap: () {}),
              DovoListTile(title: longText, enabled: false, onTap: () {}),
              DovoListTile(title: 'Delete', destructive: true, onTap: () {}),
            ],
          ),
        );
        expectNoErrors(tester);
        await tester.tap(find.byType(DovoListTile).first);
        await tester.pump();
        expect(tapped, isTrue);
      });

      testWidgets('switch and switch row toggle', (tester) async {
        var value = false;
        var rowValue = true;
        await pumpKit(
          tester,
          surface,
          StatefulBuilder(
            builder: (context, setState) => Column(
              children: [
                DovoSwitch(value: value, onChanged: (v) => setState(() => value = v)),
                DovoSwitchRow(
                  title: longText,
                  subtitle: longText,
                  value: rowValue,
                  onChanged: (v) => setState(() => rowValue = v),
                ),
                const DovoSwitchRow(title: 'Disabled', value: true, onChanged: null),
              ],
            ),
          ),
        );
        await tester.tap(find.byType(DovoSwitch).first);
        await tester.pumpAndSettle();
        expect(value, isTrue);
        await tester.tap(find.text(longText).first);
        await tester.pumpAndSettle();
        expect(rowValue, isFalse);
        expectNoErrors(tester);
      });

      testWidgets('chips fit, and a segmented control too narrow for its labels scrolls its tabs', (tester) async {
        var selected = 'a';
        var segment = 1;
        await pumpKit(
          tester,
          surface,
          StatefulBuilder(
            builder: (context, setState) => SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  DovoChipGroup(
                    children: [
                      for (final id in ['a', 'b', longText])
                        DovoChoiceChip(
                          label: id,
                          icon: Icons.aspect_ratio,
                          selected: selected == id,
                          onTap: () => setState(() => selected = id),
                        ),
                    ],
                  ),
                  const SizedBox(height: 16),
                  DovoSegmentedControl<int>(
                    key: const ValueKey('long'),
                    value: segment,
                    onChanged: (v) => setState(() => segment = v),
                    options: [
                      for (var i = 0; i < 6; i++) DovoOption(value: i, label: '$longText $i'),
                    ],
                  ),
                  const SizedBox(height: 16),
                  DovoSegmentedControl<int>(
                    key: const ValueKey('short'),
                    value: segment,
                    onChanged: (v) => setState(() => segment = v),
                    options: const [
                      DovoOption(value: 0, label: 'A'),
                      DovoOption(value: 1, label: 'B', icon: Icons.star),
                      DovoOption(value: 2, label: 'C'),
                    ],
                  ),
                ],
              ),
            ),
          ),
        );
        expectNoErrors(tester);
        final longControl = find.byKey(const ValueKey('long'));
        expect(find.descendant(of: longControl, matching: find.byType(DovoChoiceChip)), findsNothing, reason: 'no pills');
        final row = find.descendant(of: longControl, matching: find.byType(SingleChildScrollView));
        expect(tester.widget<SingleChildScrollView>(row).scrollDirection, Axis.horizontal);
        expect(find.descendant(of: longControl, matching: find.text('$longText 1')), findsOneWidget, reason: 'whole labels');
        final shortControl = find.byKey(const ValueKey('short'));
        expect(find.descendant(of: shortControl, matching: find.byType(DovoChoiceChip)), findsNothing);

        await tester.tap(find.text('C'));
        await tester.pumpAndSettle();
        expect(segment, 2);
        await tester.tap(find.text('b'));
        await tester.pumpAndSettle();
        expect(selected, 'b');
        expectNoErrors(tester);
      });

      testWidgets('horizontal and vertical sliders change value by drag and tap', (tester) async {
        var h = 0.2;
        var v = 0.0;
        var tight = 0.5;
        await pumpKit(
          tester,
          surface,
          StatefulBuilder(
            builder: (context, setState) => Column(
              children: [
                SizedBox(
                  width: 200,
                  child: DovoSlider(
                    key: const ValueKey('h'),
                    value: h,
                    onChanged: (x) => setState(() => h = x),
                  ),
                ),
                SizedBox(
                  width: 24,
                  height: 160,
                  child: DovoSlider(
                    key: const ValueKey('v'),
                    value: v,
                    min: -12,
                    max: 12,
                    origin: 0,
                    axis: Axis.vertical,
                    onChanged: (x) => setState(() => v = x),
                  ),
                ),
                SizedBox(
                  width: 24,
                  child: DovoSlider(value: tight, divisions: 4, onChanged: (x) => setState(() => tight = x)),
                ),
                const SizedBox(width: 120, child: DovoSlider(value: 0.5, onChanged: null)),
              ],
            ),
          ),
        );
        expectNoErrors(tester);

        await tester.drag(find.byKey(const ValueKey('h')), const Offset(80, 0));
        await tester.pumpAndSettle();
        expect(h, greaterThan(0.6));

        await tester.drag(find.byKey(const ValueKey('v')), const Offset(0, -50));
        await tester.pumpAndSettle();
        expect(v, greaterThan(3));

        final hRect = tester.getRect(find.byKey(const ValueKey('h')));
        await tester.tapAt(Offset(hRect.left + 2, hRect.center.dy));
        await tester.pumpAndSettle();
        expect(h, lessThan(0.05));
        expect(tight, anyOf(0.0, 0.25, 0.5, 0.75, 1.0));
        expectNoErrors(tester);
      });

      testWidgets('volume slider and seek bar survive tight widths', (tester) async {
        var volume = 250.0;
        Duration? seeked;
        await pumpKit(
          tester,
          surface,
          StatefulBuilder(
            builder: (context, setState) => Column(
              children: [
                for (final width in [30.0, 70.0, 120.0, 300.0])
                  SizedBox(
                    width: width,
                    child: DovoVolumeSlider(
                      volume: volume,
                      muted: false,
                      onVolumeChanged: (x) => setState(() => volume = x),
                      onToggleMute: () {},
                    ),
                  ),
                Row(
                  children: [
                    DovoVolumeSlider(volume: 80, muted: true, onVolumeChanged: (_) {}, onToggleMute: () {}),
                  ],
                ),
                DovoSeekBar(
                  position: const Duration(seconds: 30),
                  duration: const Duration(minutes: 2),
                  buffer: const Duration(minutes: 1),
                  chapters: const [
                    Chapter(id: 0, title: 'Intro', start: Duration.zero),
                    Chapter(id: 1, title: 'Main', start: Duration(seconds: 40)),
                  ],
                  abLoop: const AbLoop(a: Duration(seconds: 10), b: Duration(seconds: 50)),
                  onSeek: (d) => seeked = d,
                ),
              ],
            ),
          ),
        );
        expectNoErrors(tester);
        final seekRect = tester.getRect(find.byType(DovoSeekBar));
        await tester.tapAt(Offset(seekRect.right - 3, seekRect.center.dy));
        await tester.pumpAndSettle();
        expect(seeked, isNotNull);
        expect(seeked!.inSeconds, greaterThan(100));
        expectNoErrors(tester);
      });

      testWidgets('empty state, text field, logo and spinner render in small boxes', (tester) async {
        final controller = TextEditingController(text: 'hello');
        addTearDown(controller.dispose);
        await pumpKit(
          tester,
          surface,
          Column(
            children: [
              SizedBox(
                height: 160,
                child: DovoEmptyState(
                  icon: Icons.video_library_rounded,
                  title: longText,
                  message: longText,
                  actions: [
                    DovoButton.primary(label: 'Open files', icon: Icons.folder_open, onPressed: () {}),
                    DovoButton.secondary(label: 'Open URL', icon: Icons.link, onPressed: () {}),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(8),
                child: DovoTextField(
                  controller: controller,
                  hint: longText,
                  prefixIcon: Icons.search,
                  errorText: longText,
                ),
              ),
              const Row(
                children: [
                  DovoLogo(size: 16),
                  DovoLogo(size: 64),
                  DovoSpinner(),
                ],
              ),
              const DovoSurface(
                shadow: DovoShadow.soft,
                padding: EdgeInsets.all(12),
                child: Text('Surface'),
              ),
            ],
          ),
        );
        await tester.pump(const Duration(milliseconds: 300));
        expectNoErrors(tester);

        await tester.tap(find.byIcon(DovoIcons.clear));
        await tester.pump();
        expect(controller.text, isEmpty);
        expectNoErrors(tester);
      });
    });
  }

  testWidgets('segmented control drops its icons before its tabs scroll', (tester) async {
    const surface = Surface('wide', Size(1200, 800), 1.0, TargetPlatform.macOS);
    late TextStyle base;
    await pumpKit(tester, surface, Builder(builder: (context) {
      base = DefaultTextStyle.of(context).style;
      return const SizedBox();
    }));
    final painter = TextPainter(
      text: TextSpan(text: 'Option', style: base.merge(const TextStyle(fontSize: 13, fontWeight: FontWeight.w600))),
      textDirection: TextDirection.ltr,
    )..layout();
    final label = painter.width;
    painter.dispose();

    Future<void> pumpAt(double segment) => pumpKit(
          tester,
          surface,
          Center(
            child: SizedBox(
              // Two segments plus the 3pt inset on each side.
              width: segment * 2 + 6,
              child: DovoSegmentedControl<int>(
                value: 0,
                onChanged: (_) {},
                options: const [
                  DovoOption(value: 0, label: 'Option', icon: Icons.star),
                  DovoOption(value: 1, label: 'Option', icon: Icons.bolt),
                ],
              ),
            ),
          ),
        );

    // Label, 6pt gap and 15pt icon, plus 10pt padding each side.
    await pumpAt(label + 21 + 20 + 4);
    expect(find.byIcon(Icons.star), findsOneWidget);
    expect(find.byType(DovoChoiceChip), findsNothing);

    await pumpAt(label + 20 + 8);
    expect(find.byIcon(Icons.star), findsNothing, reason: 'the icons make way for the labels');
    expect(find.byType(DovoChoiceChip), findsNothing, reason: 'still a segmented control');
    expect(find.text('Option'), findsNWidgets(2));

    await pumpAt(label + 20 - 8);
    expect(find.byType(DovoChoiceChip), findsNothing, reason: 'no pills');
    expect(find.byType(SingleChildScrollView), findsOneWidget, reason: 'the tabs scroll');
    expect(find.text('Option'), findsNWidgets(2));
    expectNoErrors(tester);
  });
}
