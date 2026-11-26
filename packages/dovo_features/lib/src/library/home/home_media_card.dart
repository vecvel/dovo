// The Home's media cards (DESIGN_SYSTEM §8 "Media card", §10.3 #1): Continue watching as a
// horizontal row of 16:9 cards, and the same cards as a grid once expanded with Show all.
//
// A card is a `surface` card, radius 14, padding 5, holding a 16:9 thumbnail at radius 10 with a
// play disc, an optional episode badge, a duration badge and a 3 pt progress bar; under it a
// one-line title, a footnote line and the item's menu. Cards in a row share one height.

import 'dart:math' as math;

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';

import '../../flags.dart';
import 'home_grid.dart' show homeAdaptiveColumns, homeCardCellWidth;

/// One media card.
class HomeMediaCard extends StatelessWidget {
  /// A card for [title]; the fields mirror the 1.1 Continue watching row.
  const HomeMediaCard({
    super.key,
    required this.title,
    required this.icon,
    this.subtitle,
    this.badge,
    this.duration,
    this.progress,
    this.dimmed = false,
    this.onTap,
    this.trailing,
    this.semanticLabel,
    this.thumbnail,
    this.showPlay = true,
  });

  /// The media title (one line).
  final String title;

  /// The type glyph drawn on the neutral placeholder (§2.5).
  final IconData icon;

  /// The footnote line (time left, host, length, or "File not found").
  final String? subtitle;

  /// The episode label (`S01E02`), drawn on the thumbnail's top corner.
  final String? badge;

  /// The length label on the thumbnail (`52:00`), or null.
  final String? duration;

  /// Watched fraction (0–1); no bar at 0 or null.
  final double? progress;

  /// A missing file: the thumbnail fades and the footnote takes the error colour.
  final bool dimmed;

  /// Plays the item.
  final VoidCallback? onTap;

  /// The item's menu button, beside the title.
  final Widget? trailing;

  /// Overrides the merged semantics of the card's text.
  final String? semanticLabel;

  /// The thumbnail image (filling the 16:9 frame); null draws the neutral placeholder (§2.5).
  final Widget? thumbnail;

  /// Whether the play disc sits on the thumbnail (media); off for projects and documents.
  final bool showPlay;

  @override
  Widget build(BuildContext context) {
    final showProgress = (progress ?? 0) > 0;
    final frame = AspectRatio(
      aspectRatio: 16 / 9,
      // Flush with the card's top edges and unrounded (owner 2026-11-25): the card's own corners
      // clip it.
      child: ClipRect(
        child: Stack(
          fit: StackFit.expand,
          children: [
            Opacity(
              opacity: dimmed ? 0.45 : 1,
              child: thumbnail ?? HomeMediaPlaceholder(icon: icon),
            ),
            // Files Home (owner 2026-11-23): the play triangle only over a real frame, with no disc
            // behind it; without a frame the placeholder's own video icon already says what it is,
            // and a second triangle on top of it collided with its frame. Flag off keeps 1.1's disc.
            if (!dimmed && showPlay && FeatureFlags.filesHomeEnabled && thumbnail != null)
              const Center(child: DovoIcon(DovoIcons.play, size: 22, color: DovoColors.textPrimary))
            else if (!dimmed && showPlay && !FeatureFlags.filesHomeEnabled)
              Center(
                child: Container(
                  width: 30,
                  height: 30,
                  decoration: const BoxDecoration(color: Color(0x73000000), shape: BoxShape.circle),
                  child: const DovoIcon(DovoIcons.play, size: 18, color: DovoColors.textPrimary),
                ),
              ),
            if (badge case final badge?) PositionedDirectional(top: 6, start: 6, child: _ThumbLabel(badge)),
            if (duration case final duration?)
              PositionedDirectional(
                  bottom: 6 + (showProgress ? _ThumbProgress.height : 0), end: 6, child: _ThumbLabel(duration)),
            // The progress runs edge to edge on the seam between the picture and the details
            // (owner 2026-11-26), as video apps show it.
            if (showProgress)
              PositionedDirectional(
                start: 0,
                end: 0,
                bottom: 0,
                child: _ThumbProgress(progress: progress!.clamp(0.0, 1.0)),
              ),
          ],
        ),
      ),
    );
    final text = Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(9, 6, 5, 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: DovoTextStyles.subhead.copyWith(
                    fontWeight: FontWeight.w500,
                    height: 20 / 15,
                    color: dimmed ? DovoColors.textSecondary : DovoColors.textPrimary,
                  ),
                ),
                if (subtitle != null) ...[
                  const SizedBox(height: 2),
                  Text(
                    subtitle!,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: DovoTextStyles.footnote.copyWith(
                      height: 16 / 13,
                      color: dimmed ? DovoColors.errorLight : DovoColors.textSecondary,
                    ),
                  ),
                ],
              ],
            ),
          ),
          if (trailing != null) trailing!,
        ],
      ),
    );
    return DovoPressable.builder(
      onTap: onTap,
      semanticLabel: semanticLabel,
      isButton: onTap != null,
      // The thumbnail runs to the card's outer edge on every side (owner 2026-11-25): the card's
      // hairline is painted behind the content without insetting it, so it only shows around the
      // text below the thumbnail.
      builder: (context, state) => DecoratedBox(
        // Keyboard focus only; drawn on the card's own edge so a row never clips it.
        position: DecorationPosition.foreground,
        decoration: DovoDepth.focusRing(focused: state.focused, borderRadius: DovoRadius.mediaAll),
        child: DecoratedBox(
          decoration: DovoDepth.card(borderRadius: DovoRadius.mediaAll),
          child: ClipPath(
            clipper: ShapeBorderClipper(shape: DovoDepth.shape(DovoRadius.mediaAll)),
            // In a grid or a row the card can be taller than its lines (room for the More
            // button's target): the details sit centred under the picture, not pinned to it.
            child: DovoCardBody(picture: frame, details: text),
          ),
        ),
      ),
    );
  }
}

/// The neutral thumbnail placeholder (§2.5): a `#1C1C1E` tile with a centred 20 pt type glyph.
class HomeMediaPlaceholder extends StatelessWidget {
  /// A placeholder showing [icon].
  const HomeMediaPlaceholder({super.key, required this.icon});

  /// The type glyph.
  final IconData icon;

  @override
  Widget build(BuildContext context) => ColoredBox(
        color: DovoColors.mediaPlaceholder,
        child: Center(child: DovoIcon(icon, size: 20, color: DovoColors.textSecondary)),
      );
}

/// The height of a [HomeMediaCard] [width] wide with a footnote line in [context] (its text
/// scale and pointer kind): the 5 pt padding inside the hairline, the 16:9 thumbnail and the two
/// text lines, or the More button's target when [menu] is set and taller. Grids give every card
/// this height, so the cards of a row are always equal.
double homeMediaCardExtent(double width, BuildContext context, {bool menu = true}) {
  final scaler = MediaQuery.textScalerOf(context);
  const inset = 0.0;
  final thumb = width * 9 / 16;
  final text = scaler.scale(20) + 2 + scaler.scale(16);
  final button = menu ? (context.isTouchPlatform ? DovoSpacing.minTapTarget : 40.0) : 0.0;
  return (inset + thumb + 6 + math.max(text, button) + 6 + 1).ceilToDouble();
}

/// A duration or episode label on a thumbnail: black 55 %, radius 5.
class _ThumbLabel extends StatelessWidget {
  const _ThumbLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Container(
        padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
        decoration: const ShapeDecoration(
          color: Color(0x8C000000),
          shape: RoundedSuperellipseBorder(borderRadius: BorderRadius.all(Radius.circular(5))),
        ),
        child: Text(text, maxLines: 1, style: DovoTextStyles.captionStrong.copyWith(fontSize: 11, height: 1.3)),
      );
}

/// The watched part along the thumbnail's bottom edge: `primary` over the track, square ends, flush
/// with the seam between the picture and the details.
class _ThumbProgress extends StatelessWidget {
  const _ThumbProgress({required this.progress});

  final double progress;

  /// The line's thickness.
  static const double height = 3;

  @override
  Widget build(BuildContext context) => Semantics(
        label: '${(progress * 100).round()}% watched',
        child: Container(
          height: height,
          color: DovoColors.trackBackground,
          alignment: AlignmentDirectional.centerStart,
          child: FractionallySizedBox(
            widthFactor: progress,
            heightFactor: 1,
            child: const ColoredBox(color: DovoColors.primary),
          ),
        ),
      );
}

/// The gap between media cards (§5 grid gap).
const double homeMediaCardGap = 10;

/// The width of a card in a horizontal row [width] wide. With Files Home, the Videos tab's card:
/// one cell of its grid at this width (2 / 4 / 6 columns). Flag off, 1.1's width.
double homeMediaCardWidth(double width) {
  if (!FeatureFlags.filesHomeEnabled) {
    // 1.1: as many whole cards of at least 250 pt as fit, plus a peek of the next one.
    if (!width.isFinite || width <= 0) return 240;
    final whole = math.max(1, (width / 250).floor());
    return (width - homeMediaCardGap * whole) / (whole + 0.4);
  }
  if (!width.isFinite || width <= 0) return 180;
  // The Videos tab's card size (owner 2026-11-23): the same columns as its grid at this width.
  return homeCardCellWidth(width, homeAdaptiveColumns(width));
}

/// How many columns the expanded (Show all) grid uses in [width]: the Videos tab's with Files Home,
/// otherwise cards of at least 160 pt (1.1).
int homeMediaGridColumns(double width) => FeatureFlags.filesHomeEnabled
    ? homeAdaptiveColumns(width)
    : math.max(1, ((width + homeMediaCardGap) / (160 + homeMediaCardGap)).floor());

/// Continue watching collapsed: one horizontal, scrollable row of equal-height cards. The row is
/// clipped to its column at the sides (it never paints under a neighbouring column) but not above
/// or below, so a card's focus ring is never cut.
class HomeMediaCardRow extends StatelessWidget {
  /// A row of [children] (usually [HomeMediaCard]s).
  const HomeMediaCardRow({super.key, required this.children});

  /// The cards.
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final cardWidth = homeMediaCardWidth(constraints.maxWidth);
        return ClipRect(
          clipper: const _SidesClipper(),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            clipBehavior: Clip.none,
            child: IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < children.length; i++) ...[
                    if (i > 0) const SizedBox(width: homeMediaCardGap),
                    SizedBox(width: cardWidth, child: children[i]),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Clips at the left and right edges only, with room above and below for focus rings.
class _SidesClipper extends CustomClipper<Rect> {
  const _SidesClipper();

  @override
  Rect getClip(Size size) => Rect.fromLTRB(0, -DovoSpacing.sm, size.width, size.height + DovoSpacing.sm);

  @override
  bool shouldReclip(_SidesClipper oldClipper) => false;
}

/// Continue watching expanded: the cards as a grid, each row of equal height.
class HomeMediaCardGrid extends StatelessWidget {
  /// A grid of [children].
  const HomeMediaCardGrid({super.key, required this.children});

  /// The cards.
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final columns = homeMediaGridColumns(constraints.maxWidth);
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var start = 0; start < children.length; start += columns) ...[
              if (start > 0) const SizedBox(height: homeMediaCardGap),
              IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (var i = 0; i < columns; i++) ...[
                      if (i > 0) const SizedBox(width: homeMediaCardGap),
                      Expanded(child: start + i < children.length ? children[start + i] : const SizedBox.shrink()),
                    ],
                  ],
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}
