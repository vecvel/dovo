import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:dovo_ui_kit/src/foundation/dovo_internal.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

void main() {
  test('pageGutter is 16 below 600, 24 below 1024, 32 from 1024; pageInsets is symmetric', () {
    expect(DovoSpacing.pageGutter(280), 16);
    expect(DovoSpacing.pageGutter(599.9), 16);
    expect(DovoSpacing.pageGutter(600), 24);
    expect(DovoSpacing.pageGutter(1023.9), 24);
    expect(DovoSpacing.pageGutter(1024), 32);
    expect(DovoSpacing.pageGutter(2560), 32);
    expect(DovoSpacing.pageInsets(1280), const EdgeInsets.symmetric(horizontal: 32));
  });

  test('foregroundOn picks the higher-contrast text color', () {
    expect(DovoColors.foregroundOn(DovoColors.primary), DovoColors.textPrimary);
    expect(DovoColors.foregroundOn(DovoColors.surfaceElevated), DovoColors.textPrimary);
    expect(DovoColors.foregroundOn(Colors.white), DovoColors.textOnLight);
    expect(DovoColors.foregroundOn(DovoColors.boostBand), DovoColors.textOnLight);
  });

  test('Cinema B values match DESIGN_SYSTEM.md §2 and §13', () {
    expect(DovoColors.background, const Color(0xFF000000));
    expect(DovoColors.surface, const Color(0xFF141414));
    expect(DovoColors.surfaceElevated, const Color(0xFF222222));
    expect(DovoColors.surfaceElevatedHigher, const Color(0xFF2A2A2C));
    expect(DovoColors.primary, const Color(0xFFB20710));
    expect(DovoColors.primaryLight, const Color(0xFFFF5A62));
    // Success follows the app's red (owner 2026-11-23), never green.
    expect(DovoColors.success, DovoColors.primaryLight);
    expect(DovoColors.warning, const Color(0xFFFFD60A));
    expect(DovoColors.error, const Color(0xFFFF9F0A), reason: 'errors are orange: red is the accent');
    expect(DovoColors.destructive, const Color(0xFFFF5A62));
    expect(DovoColors.destructive, DovoColors.primaryLight, reason: 'Delete keeps 4.5:1 on menus');
    expect(DovoColors.textSecondary, const Color(0xFF9A9A9A));
    expect(DovoColors.textMuted, const Color(0xFF929292));
    expect(DovoColors.focusRing.withValues(alpha: 1), const Color(0xFFFF5A62));
    expect(DovoColors.focusRing.a, closeTo(0.55, 0.01));
    expect(
      [DovoRadius.xs, DovoRadius.tile, DovoRadius.thumb, DovoRadius.control, DovoRadius.media,
        DovoRadius.card, DovoRadius.toast, DovoRadius.sheet],
      [6, 8, 10, 12, 14, 16, 20, 24],
    );
    expect(DovoRadius.sheetTop, const BorderRadius.vertical(top: Radius.circular(24)));
  });

  test('text tokens meet contrast targets on surfaces', () {
    for (final bg in [DovoColors.background, DovoColors.surface, DovoColors.surfaceElevated, DovoColors.surfaceElevatedHigher]) {
      expect(DovoColors.contrastRatio(DovoColors.textSecondary, bg), greaterThanOrEqualTo(4.5));
      expect(DovoColors.contrastRatio(DovoColors.textPrimary, bg), greaterThanOrEqualTo(4.5));
      // Placeholders, captions and disabled labels (#929292): 4.5:1 up to menus and icon tiles.
      expect(DovoColors.contrastRatio(DovoColors.textMuted, bg), greaterThanOrEqualTo(4.5));
    }
    expect(DovoColors.contrastRatio(Colors.white, Colors.black), closeTo(21, 0.01));
  });

  test('every foreground/background pair the components draw meets its contrast target', () {
    double ratio(Color fg, Color bg) => DovoColors.contrastRatio(fg, bg);

    // Filled, text-bearing controls: primary button, selected chip and segment, secondary button.
    expect(ratio(DovoColors.foregroundOn(DovoColors.primary), DovoColors.primary), greaterThanOrEqualTo(7));
    for (final fill in [DovoColors.surfaceElevated, DovoColors.surfaceElevatedHigher]) {
      expect(ratio(DovoColors.foregroundOn(fill), fill), greaterThanOrEqualTo(4.5));
    }
    // Red text on dark is primaryLight: 4.5:1 on the background, cards and raised items.
    for (final page in [DovoColors.background, DovoColors.surface, DovoColors.surfaceElevated]) {
      expect(ratio(DovoColors.primaryLight, page), greaterThanOrEqualTo(4.5));
    }
    for (final page in [DovoColors.background, DovoColors.surface]) {
      expect(ratio(DovoColors.destructive, Color.alphaBlend(DovoColors.destructiveSoft, page)), greaterThanOrEqualTo(4.5));
    }
    for (final page in [DovoColors.background, DovoColors.surface, DovoColors.surfaceElevated]) {
      expect(ratio(DovoColors.primaryLight, page), greaterThanOrEqualTo(3));
      expect(ratio(DovoColors.primaryLight, Color.alphaBlend(DovoColors.primaryTonal, page)), greaterThanOrEqualTo(3));
      expect(ratio(DovoColors.textPrimary, Color.alphaBlend(DovoColors.primarySoft, page)), greaterThanOrEqualTo(4.5));
      expect(ratio(DovoColors.errorLight, page), greaterThanOrEqualTo(4.5));
      expect(ratio(DovoColors.error, page), greaterThanOrEqualTo(4.5));
      expect(ratio(DovoColors.textSecondary, page), greaterThanOrEqualTo(4.5));
    }
    // Text fields and dropdown triggers, resting and focused/open.
    for (final fill in [DovoColors.surfaceElevated, DovoColors.fieldActive]) {
      for (final fg in [DovoColors.textPrimary, DovoColors.textSecondary]) {
        expect(ratio(fg, fill), greaterThanOrEqualTo(4.5), reason: '$fg on $fill');
      }
      // Placeholders: 4.5:1 on the resting fill, 4:1 on the focused fill.
      expect(ratio(DovoColors.textMuted, fill),
          greaterThanOrEqualTo(fill == DovoColors.surfaceElevated ? 4.5 : 4.0));
    }
  });

  test('the focus ring is the one coloured edge: primaryLight at 55 %, 2 pt', () {
    expect(DovoBorders.focus.color, DovoColors.focusRing);
    expect(DovoBorders.focus.color.a, closeTo(0.55, 0.01));
    expect(DovoBorders.focus.width, 2);
  });

  test('shadows stay soft and borders stay hairline', () {
    for (final shadow in [...DovoShadows.subtle, ...DovoShadows.soft]) {
      expect(shadow.blurRadius, greaterThanOrEqualTo(16));
      expect(shadow.spreadRadius, lessThanOrEqualTo(0));
      expect(shadow.color.a, lessThanOrEqualTo(0.35));
    }
    expect(DovoShadows.card, hasLength(2));
    expect(DovoShadows.raised, hasLength(1));
    // No bright outlines (owner rule): every hairline is white at 12 % or less.
    for (final c in [
      DovoColors.hairline,
      DovoColors.hairlineSubtle,
      DovoColors.divider,
      DovoColors.border,
      DovoColors.borderBright,
    ]) {
      expect(c.a, lessThanOrEqualTo(0.125));
    }
    expect(DovoColors.hairline.a, closeTo(0.07, 0.005));
    expect(DovoBorders.width, 0.5);
  });

  test('DovoDepth recipes carry the hairline, top highlight and shadows of §3', () {
    final card = DovoDepth.card();
    expect(card.color, DovoColors.surface);
    expect(card.shadows, DovoShadows.card);
    final border = card.shape as DovoDepthBorder;
    expect(border.side, DovoBorders.hairline);
    expect(border.highlight, DovoColors.highlight);
    expect(border.borderRadius, DovoRadius.cardAll);
    expect(border, isA<RoundedSuperellipseBorder>(), reason: 'continuous corners');

    final primary = DovoDepth.primary();
    expect(primary.color, DovoColors.primary);
    expect((primary.shape as DovoDepthBorder).highlight.a, closeTo(0.18, 0.01));
    expect(primary.shadows, DovoShadows.raised);

    final tile = DovoDepth.iconTile();
    expect(tile.color, DovoColors.surfaceElevatedHigher);
    expect((tile.shape as DovoDepthBorder).side.color.a, closeTo(0.10, 0.01));
    expect((tile.shape as DovoDepthBorder).highlight.a, closeTo(0.12, 0.01));
    expect((tile.shape as DovoDepthBorder).borderRadius, DovoRadius.tileAll);
  });

  testWidgets('DovoDepthBorder paints its top highlight inside the shape', (tester) async {
    final key = GlobalKey();
    await tester.pumpWidget(Center(
      child: RepaintBoundary(
        key: key,
        child: Container(
          width: 80,
          height: 40,
          color: Colors.black,
          child: const DecoratedBox(
            decoration: ShapeDecoration(
              color: Colors.black,
              shape: DovoDepthBorder(borderRadius: DovoRadius.controlAll, highlight: Colors.white),
            ),
          ),
        ),
      ),
    ));
    final ro = key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final bytes = (await tester.runAsync(() async {
      final image = await ro.toImage();
      final data = await image.toByteData();
      image.dispose();
      return data!;
    }))!;
    int red(int x, int y) => bytes.getUint8((y * 80 + x) * 4);
    expect(red(40, 0), greaterThan(200), reason: 'top edge highlighted');
    expect(red(40, 20), 0, reason: 'interior untouched');
    expect(red(40, 39), 0, reason: 'no highlight at the bottom');
  });

  testWidgets('breakpoint extension follows window width', (tester) async {
    tester.view.physicalSize = const Size(500, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    late BuildContext ctx;
    await tester.pumpWidget(MaterialApp(home: Builder(builder: (context) {
      ctx = context;
      return const SizedBox();
    })));
    expect(ctx.isCompact, isTrue);
    expect(ctx.isMedium, isFalse);

    tester.view.physicalSize = const Size(700, 800);
    await tester.pump();
    expect(ctx.isMedium, isTrue);

    tester.view.physicalSize = const Size(1000, 800);
    await tester.pump();
    expect(ctx.isExpanded, isTrue);
  });

  test('hover and press leave a fill untouched (owner rule); only keyboard focus tints it', () {
    const hover = DovoPressState(pressed: false, hovered: true, focused: false, enabled: true);
    const press = DovoPressState(pressed: true, hovered: true, focused: false, enabled: true);
    const focus = DovoPressState(pressed: false, hovered: false, focused: true, enabled: true);
    for (final fill in [DovoColors.primary, DovoColors.surfaceElevated, DovoColors.fieldActive]) {
      expect(dovoInteractiveFill(fill, hover), fill);
      expect(dovoInteractiveFill(fill, press), fill);
      expect(dovoInteractiveFill(fill, focus), isNot(fill));
    }
  });

  test('hover, focus and press fills keep labels on filled controls at 4.5:1', () {
    const states = [
      DovoPressState(pressed: false, hovered: true, focused: false, enabled: true),
      DovoPressState(pressed: false, hovered: false, focused: true, enabled: true),
      DovoPressState(pressed: true, hovered: false, focused: false, enabled: true),
    ];
    for (final fill in [DovoColors.primary, DovoColors.surfaceElevated, DovoColors.fieldActive]) {
      final label = DovoColors.foregroundOn(fill);
      for (final state in states) {
        final tinted = dovoInteractiveFill(fill, state);
        expect(DovoColors.contrastRatio(label, tinted), greaterThanOrEqualTo(4.5), reason: '$fill $state');
      }
    }
    for (final state in states) {
      final trigger = dovoInteractiveFill(DovoColors.fieldActive, state);
      expect(DovoColors.contrastRatio(DovoColors.textSecondary, trigger), greaterThanOrEqualTo(4.5));
    }
  });

  test('Figtree is the one typeface, applied to every text style through the theme', () {
    final theme = DovoTheme.darkTheme;
    for (final style in [
      theme.textTheme.bodyLarge,
      theme.textTheme.bodyMedium,
      theme.textTheme.bodySmall,
      theme.textTheme.titleLarge,
      theme.textTheme.titleMedium,
      theme.textTheme.labelLarge,
      theme.textTheme.headlineMedium,
      theme.primaryTextTheme.bodyMedium,
    ]) {
      expect(style?.fontFamily, DovoFonts.family);
    }
    expect(DovoFonts.files, everyElement(startsWith('packages/dovo_ui_kit/fonts/Figtree-')));
  });
}
