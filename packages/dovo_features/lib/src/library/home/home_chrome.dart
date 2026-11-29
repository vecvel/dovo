// The Home's chrome (DESIGN_SYSTEM §10.1, §10.5): the top bar (logo tile, the "Dovo" large
// title and the round toolbar buttons), the search row (the search field and its square icon
// buttons, equal heights: Sort and filter, and Close while a search is open) and, on compact
// widths, the phone tab bar (Library · Editor · AI Studio · More). Kit tokens only; every icon-only control has a tooltip and a semantics label,
// and every target is at least 44 pt.

import 'dart:math' as math;

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';

/// Whether the Home at [width] is a phone layout: the top bar keeps only Import, and the editor
/// and settings move to the bottom tab bar (§10.5).
bool homeIsCompact(double width) => DovoBreakpoints.isCompactWidth(width);

/// The labels and keys of the Home chrome (tests and the app read them).
abstract final class HomeChromeLabels {
  /// The Import (+) button's tooltip and semantics label.
  static const String import = 'Import';

  /// The Import menu item that opens the import sheet (Files Home only).
  static const String importToLibrary = 'Import to Dovo…';

  /// The Sort and filter button's tooltip.
  static const String filter = 'Sort and filter';

  /// The open search's close button: its tooltip and semantics label.
  static const String closeSearch = 'Close search';

  /// The video editor button's tooltip.
  static const String editor = 'Video editor';

  /// The video editor button's semantics label.
  static const String editorSemantics = 'Open video editor';

  /// The phone tab bar's editor item (its label and spoken name).
  static const String editTab = 'Editor';

  /// The settings button's tooltip.
  static const String settings = 'Settings';
}

/// The top bar's row height: the toolbar buttons (a 44 pt target on touch, the 34 pt circle with
/// a pointer), or the large title's line when the text scale makes it taller.
double homeTopBarRowHeight(BuildContext context) => math.max(
      context.isTouchPlatform ? DovoSpacing.minTapTarget : DovoIconButton.toolbarSize,
      MediaQuery.textScalerOf(context).scale(DovoTextStyles.largeTitle.fontSize!) * DovoTextStyles.largeTitle.height!,
    );

/// The Home's top bar row: the logo tile, "Dovo" and the trailing [actions].
///
/// The logo and the large title keep their size while the page scrolls (§10.1; owner 2026-11-22:
/// no shrinking header). The title is one "Dovo" header for screen readers.
class HomeTopBar extends StatelessWidget {
  /// A bar with [actions] (toolbar circles) at the end.
  const HomeTopBar({super.key, required this.actions, required this.compact});

  /// The round buttons, in order.
  final List<Widget> actions;

  /// Phone layout: a 28 pt logo tile (32 pt otherwise).
  final bool compact;

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: homeTopBarRowHeight(context),
      child: Row(
        children: [
          DovoLogo(
            key: const ValueKey('home-title-logo'),
            size: compact ? DovoControlSizes.compactLogo : DovoControlSizes.compact,
          ),
          const SizedBox(width: DovoSpacing.sm),
          Expanded(
            child: Semantics(
              key: const ValueKey('home-title'),
              header: true,
              child: Text(
                'Dovo',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: DovoTextStyles.largeTitle,
              ),
            ),
          ),
          // Fixed-size buttons: the title ellipsizes first.
          for (final action in actions) ...[
            const SizedBox(width: DovoSpacing.sm),
            action,
          ],
        ],
      ),
    );
  }
}

/// Animated Wi-Fi broadcast button shown left of [HomeImportButton] while a Wi-Fi share is active.
/// Drawn bare (no circle background) with waves sweeping bottom-to-top from [DovoColors.surfaceElevated]
/// into [DovoColors.primaryLight].
class HomeWifiShareButton extends StatefulWidget {
  const HomeWifiShareButton({
    super.key,
    required this.onPressed,
    this.tooltip = 'Sharing on Wi-Fi',
  });

  final VoidCallback onPressed;
  final String tooltip;

  @override
  State<HomeWifiShareButton> createState() => _HomeWifiShareButtonState();
}

class _HomeWifiShareButtonState extends State<HomeWifiShareButton> with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1500),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _pulse.stop();
      _pulse.value = 0;
    } else if (!_pulse.isAnimating) {
      _pulse.repeat();
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final hit = context.isTouchPlatform ? math.max(DovoIconButton.toolbarSize, DovoSpacing.minTapTarget) : DovoIconButton.toolbarSize;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    return DovoPressable.builder(
      key: const ValueKey('home-wifi-share'),
      onTap: widget.onPressed,
      tooltip: widget.tooltip,
      semanticLabel: widget.tooltip,
      builder: (context, state) => SizedBox(
        width: hit,
        height: hit,
        child: Center(
          child: DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: state.focused ? Border.fromBorderSide(DovoBorders.focus) : null,
            ),
            child: SizedBox.square(
              dimension: DovoIconButton.toolbarSize,
              child: Center(
                child: SizedBox.square(
                  dimension: DovoIconSizes.lg,
                  child: CustomPaint(
                    painter: _WifiWavePainter(animation: _pulse, reduceMotion: reduceMotion),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _WifiWavePainter extends CustomPainter {
  _WifiWavePainter({required this.animation, required this.reduceMotion}) : super(repaint: animation);

  final Animation<double> animation;
  final bool reduceMotion;

  static final DovoIconDrawing _drawing = DovoIcons.network.drawing;
  static final List<Path> _strokeWaves = () {
    final arcPaths = [
      for (final metric in DovoIconPainter.pathsOf(_drawing)[0].computeMetrics()) metric.extractPath(0, metric.length),
    ]..sort((a, b) => b.getBounds().bottom.compareTo(a.getBounds().bottom));
    return arcPaths;
  }();
  static final Path _dotPath = DovoIconPainter.pathsOf(_drawing)[1];

  Color _colorForLevel(int level) {
    if (reduceMotion) return DovoColors.primaryLight;
    final t = animation.value;
    final fadeOut = t <= 0.68 ? 1.0 : ((0.94 - t) / 0.26).clamp(0.0, 1.0);
    final riseStart = level * 0.12;
    final rise = ((t - riseStart) / 0.20).clamp(0.0, 1.0);
    final intensity = rise * fadeOut;
    return Color.lerp(DovoColors.surfaceElevated, DovoColors.primaryLight, intensity)!;
  }

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final scale = math.min(size.width, size.height) / 24;
    canvas.save();
    canvas.translate((size.width - 24 * scale) / 2, (size.height - 24 * scale) / 2);
    canvas.scale(scale);

    canvas.drawPath(_dotPath, Paint()..isAntiAlias = true..color = _colorForLevel(0));

    final strokeWidth = _drawing.paths[0].width;
    for (var i = 0; i < _strokeWaves.length; i++) {
      final paint = Paint()
        ..isAntiAlias = true
        ..color = _colorForLevel(i + 1)
        ..style = PaintingStyle.stroke
        ..strokeWidth = strokeWidth
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round;
      canvas.drawPath(_strokeWaves[i], paint);
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_WifiWavePainter old) => old.animation != animation || old.reduceMotion != reduceMotion;
}

/// Animated download button shown left of [HomeWifiShareButton] while downloads
/// run in the background or wait to be opened.
class HomeDownloadingButton extends StatefulWidget {
  const HomeDownloadingButton({
    super.key,
    required this.onPressed,
    this.progress,
    this.tooltip = 'Downloads',
  });

  final VoidCallback onPressed;
  final double? progress;
  final String tooltip;

  @override
  State<HomeDownloadingButton> createState() => _HomeDownloadingButtonState();
}

class _HomeDownloadingButtonState extends State<HomeDownloadingButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1400),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (MediaQuery.disableAnimationsOf(context)) {
      _pulse.stop();
      _pulse.value = 0;
    } else if (!_pulse.isAnimating) {
      _pulse.repeat();
    }
  }

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final hit = context.isTouchPlatform
        ? math.max(DovoIconButton.toolbarSize, DovoSpacing.minTapTarget)
        : DovoIconButton.toolbarSize;
    final reduceMotion = MediaQuery.disableAnimationsOf(context);
    return DovoPressable.builder(
      key: const ValueKey('home-downloading'),
      onTap: widget.onPressed,
      tooltip: widget.tooltip,
      semanticLabel: widget.tooltip,
      builder: (context, state) => SizedBox(
        width: hit,
        height: hit,
        child: Center(
          child: DecoratedBox(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              border: state.focused
                  ? Border.fromBorderSide(DovoBorders.focus)
                  : null,
            ),
            child: SizedBox.square(
              dimension: DovoIconButton.toolbarSize,
              child: Center(
                child: SizedBox.square(
                  dimension: DovoIconSizes.lg,
                  child: CustomPaint(
                    painter: _DownloadPulsePainter(
                      animation: _pulse,
                      progress: widget.progress,
                      reduceMotion: reduceMotion,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _DownloadPulsePainter extends CustomPainter {
  _DownloadPulsePainter({
    required this.animation,
    required this.progress,
    required this.reduceMotion,
  }) : super(repaint: animation);

  final Animation<double> animation;
  final double? progress;
  final bool reduceMotion;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty) return;
    final scale = math.min(size.width, size.height) / 24;
    canvas.save();
    canvas.translate(
      (size.width - 24 * scale) / 2,
      (size.height - 24 * scale) / 2,
    );
    canvas.scale(scale);

    final trackPaint = Paint()
      ..color = DovoColors.surfaceElevated
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round;

    const ringRect = Rect.fromLTWH(2, 2, 20, 20);
    canvas.drawArc(ringRect, 0, math.pi * 2, false, trackPaint);

    final arcPaint = Paint()
      ..color = DovoColors.primaryLight
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round;

    if (progress != null) {
      final sweep = (progress!.clamp(0.04, 1.0)) * math.pi * 2;
      canvas.drawArc(ringRect, -math.pi / 2, sweep, false, arcPaint);
    } else {
      final start = -math.pi / 2 + (reduceMotion ? 0 : animation.value * math.pi * 2);
      canvas.drawArc(ringRect, start, math.pi * 0.75, false, arcPaint);
    }

    // Animated downward arrow inside the progress ring.
    final t = reduceMotion ? 0.5 : animation.value;
    final dy = reduceMotion ? 0.0 : (math.sin(t * math.pi * 2) * 1.4);
    final arrowPaint = Paint()
      ..color = Color.lerp(
        DovoColors.surfaceElevated,
        DovoColors.primaryLight,
        reduceMotion ? 1.0 : (0.55 + 0.45 * math.sin(t * math.pi * 2).abs()),
      )!
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2.0
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final arrow = Path()
      ..moveTo(12, 7.5 + dy)
      ..lineTo(12, 15.0 + dy)
      ..moveTo(8.5, 12.0 + dy)
      ..lineTo(12, 15.5 + dy)
      ..lineTo(15.5, 12.0 + dy);
    canvas.drawPath(arrow, arrowPaint);

    canvas.restore();
  }

  @override
  bool shouldRepaint(_DownloadPulsePainter old) =>
      old.animation != animation ||
      old.progress != progress ||
      old.reduceMotion != reduceMotion;
}

/// The Import (+) toolbar circle: an accent glyph that opens [entries] (Open file, Open link,
/// New video playlist, Add folder and, with the Files Home, Import to Dovo…).
class HomeImportButton extends StatelessWidget {
  /// The button; [entries] are the menu's rows.
  const HomeImportButton({super.key, required this.entries});

  /// The menu.
  final List<DovoMenuEntry> entries;

  @override
  Widget build(BuildContext context) {
    return DovoMenuAnchor(
      entries: entries,
      width: 240,
      alignment: DovoMenuAlignment.end,
      builder: (context, open, isOpen) => DovoIconButton.toolbar(
        key: const ValueKey('home-import'),
        icon: DovoIcons.add,
        accent: true,
        tooltip: HomeChromeLabels.import,
        semanticLabel: HomeChromeLabels.import,
        selected: isOpen,
        onPressed: open,
      ),
    );
  }
}

/// The search field's height at the current text scale (its line plus padding), at least
/// [DovoSpacing.controlHeight]: the filter button matches it.
double homeSearchFieldHeight(BuildContext context) => math.max(
      DovoSpacing.controlHeight,
      MediaQuery.textScalerOf(context).scale(15) * 1.3 + 2 * DovoSpacing.md,
    );

/// The search row under the title: [search] takes all the width its square [actions] leave (all
/// of it without any); every action is a [HomeSearchRowButton], as tall as the field. Search hits
/// open under the field.
class HomeSearchRow extends StatelessWidget {
  /// A row of [search] and [actions].
  const HomeSearchRow({super.key, required this.search, this.actions = const []});

  /// The search field (and its hits).
  final Widget search;

  /// The square buttons after the field, in order (Sort and filter on a library tab; Close on the
  /// Edit hub's open search); none on the Home tab.
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    return Row(
      // The hits open below the field; the buttons stay level with the field.
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(child: search),
        for (final action in actions) ...[
          const SizedBox(width: DovoSpacing.sm),
          action,
        ],
      ],
    );
  }
}

/// A square icon button of the search row (§8: radius 12, raised like the field and exactly as
/// tall, [homeSearchFieldHeight] square): Sort and filter, or Close on an open search. [dot] adds a
/// small neutral dot at the glyph's top end while a non-default choice is on (no outline, no
/// accent).
class HomeSearchRowButton extends StatelessWidget {
  /// A button showing [icon]; [tooltip] and [semanticLabel] name it.
  const HomeSearchRowButton({
    super.key,
    required this.icon,
    required this.tooltip,
    required this.semanticLabel,
    required this.onPressed,
    this.dot = false,
    this.dotKey,
  });

  /// The glyph's size.
  static const double iconSize = 20;

  /// The dot's diameter.
  static const double dotSize = DovoSpacing.sm;

  /// The glyph.
  final IconData icon;

  /// The pointer tooltip.
  final String tooltip;

  /// The spoken label (it says when a choice is on).
  final String semanticLabel;

  /// Called on a tap.
  final VoidCallback onPressed;

  /// Whether the "a choice is on" dot shows.
  final bool dot;

  /// The dot's key (tests).
  final Key? dotKey;

  @override
  Widget build(BuildContext context) {
    final side = homeSearchFieldHeight(context);
    return SizedBox.square(
      dimension: side,
      child: DovoPressable.builder(
        onTap: onPressed,
        tooltip: tooltip,
        semanticLabel: semanticLabel,
        builder: (context, state) => Container(
          alignment: Alignment.center,
          decoration: DovoDepth.raised(),
          foregroundDecoration: DovoDepth.focusRing(focused: state.focused),
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              DovoIcon(icon, size: iconSize, color: DovoColors.textPrimary),
              if (dot)
                PositionedDirectional(
                  top: -(DovoSpacing.xs + DovoSpacing.xxs),
                  end: -(DovoSpacing.xs + DovoSpacing.xxs),
                  child: SizedBox.square(
                    key: dotKey,
                    dimension: dotSize,
                    child: const DecoratedBox(
                      decoration: BoxDecoration(color: DovoColors.textPrimary, shape: BoxShape.circle),
                    ),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The open search's close button: ends the search ([onPressed] clears the query, drops the
/// keyboard and closes it).
class HomeSearchCloseButton extends StatelessWidget {
  /// The button.
  const HomeSearchCloseButton({super.key, required this.onPressed});

  /// Ends the search.
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => HomeSearchRowButton(
        icon: DovoIcons.close,
        tooltip: HomeChromeLabels.closeSearch,
        semanticLabel: HomeChromeLabels.closeSearch,
        onPressed: onPressed,
      );
}

/// One item of the phone tab bar.
@immutable
class HomeTabBarItem {
  /// An item labelled [label] with [icon] or the kit's tab [glyph]; [onTap] navigates.
  const HomeTabBarItem({
    required this.label,
    this.icon,
    this.glyph,
    required this.onTap,
    this.selected = false,
    this.tooltip,
    this.semanticLabel,
    this.key,
  });

  /// The visible label.
  final String label;

  /// The 20 pt icon (used when [glyph] is null).
  final IconData? icon;

  /// The kit's 22 pt tab glyph (Library, Edit), drawn in the item's state colour.
  final DovoTabGlyphKind? glyph;

  /// Opens the destination.
  final VoidCallback onTap;

  /// The current destination (Library on the Home).
  final bool selected;

  /// The pointer tooltip (defaults to none).
  final String? tooltip;

  /// The spoken label (defaults to [label]).
  final String? semanticLabel;

  /// The item's key.
  final Key? key;
}

/// The phone tab bar (§8, §10.5): `surface` at 92 % with a 7 % top hairline, 22 pt glyph slots and
/// 11 pt labels; the selected item is `primaryLight`, idle items `tabIdle`.
class HomePhoneTabBar extends StatelessWidget {
  /// A bar of [items].
  const HomePhoneTabBar({super.key, required this.items});

  /// The items, in order.
  final List<HomeTabBarItem> items;

  /// The bar's height above the bottom safe area.
  static const double height = 50;

  @override
  Widget build(BuildContext context) {
    // Toasts sit above the bar, never over it.
    return DovoBottomChrome(child: _bar(context));
  }

  Widget _bar(BuildContext context) {
    return Semantics(
      container: true,
      explicitChildNodes: true,
      label: 'Tab bar',
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: DovoColors.surface.withValues(alpha: 0.92),
          border: const Border(top: BorderSide(color: DovoColors.hairline, width: DovoBorders.width)),
        ),
        child: SafeArea(
          top: false,
          // Sized to its items (at least [height]); the Scaffold slot's constraints are loose.
          child: IntrinsicHeight(
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: height),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [for (final item in items) Expanded(child: _TabBarButton(item: item))],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _TabBarButton extends StatelessWidget {
  const _TabBarButton({required this.item});

  final HomeTabBarItem item;

  @override
  Widget build(BuildContext context) {
    final color = item.selected ? DovoColors.primaryLight : DovoColors.tabIdle;
    return DovoPressable.builder(
      key: item.key,
      onTap: item.onTap,
      tooltip: item.tooltip,
      selected: item.selected,
      semanticLabel: item.semanticLabel ?? item.label,
      builder: (context, state) => Container(
        constraints: const BoxConstraints(minHeight: DovoSpacing.minTapTarget),
        padding: const EdgeInsets.only(top: 6, bottom: 4),
        foregroundDecoration: DovoDepth.focusRing(focused: state.focused),
        child: ExcludeSemantics(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              if (item.glyph case final glyph?)
                DovoTabGlyph(glyph, size: DovoIconSizes.xl, color: color)
              else
                // The 20 pt icons sit in a 22 pt slot, so every item's label shares one baseline.
                SizedBox.square(
                  dimension: DovoIconSizes.xl,
                  child: Center(child: DovoIcon(item.icon, size: DovoIconSizes.lg, color: color)),
                ),
              const SizedBox(height: 2),
              Text(
                item.label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: DovoTextStyles.tabLabel.copyWith(color: color),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
