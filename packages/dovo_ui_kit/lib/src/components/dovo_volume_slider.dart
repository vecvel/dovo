import 'package:material_ui/material_ui.dart';

import '../theme/dovo_theme.dart';
import '../theme/dovo_tokens.dart';
import 'dovo_icon_button.dart';
import 'dovo_slider.dart';
import '../icons/dovo_icons.dart';

class DovoVolumeSlider extends StatelessWidget {
  final double volume; // 0.0 to 300.0
  final bool muted;
  final ValueChanged<double> onVolumeChanged;
  final VoidCallback onToggleMute;
  final VoidCallback? onChangeStart;
  final VoidCallback? onChangeEnd;

  const DovoVolumeSlider({
    super.key,
    required this.volume,
    required this.muted,
    required this.onVolumeChanged,
    required this.onToggleMute,
    this.onChangeStart,
    this.onChangeEnd,
  });

  static const double _sliderWidth = 96;
  static const double _boostLabelWidth = 40;
  static const double _iconSize = 36;

  @override
  Widget build(BuildContext context) {
    final effectiveVol = muted ? 0.0 : volume.clamp(0.0, 300.0);
    final isBoosted = effectiveVol > 100.0;
    final accent = isBoosted ? DovoColors.boostBand : DovoColors.primary;
    final icon = muted || effectiveVol == 0
        ? DovoIcons.volumeMuted
        : effectiveVol < 50
            ? DovoIcons.volumeNone
            : effectiveVol <= 100
                ? DovoIcons.volumeLow
                : DovoIcons.volumeHigh;
    final iconExtent = context.isTouchPlatform ? DovoSpacing.minTapTarget : _iconSize;

    final muteButton = DovoIconButton(
      icon: icon,
      size: _iconSize,
      iconSize: 20,
      color: isBoosted ? DovoColors.boostBand : DovoColors.textPrimary,
      tooltip: muted ? 'Unmute (M)' : 'Mute (M)',
      onPressed: onToggleMute,
    );
    final slider = DovoSlider(
      value: effectiveVol,
      min: 0,
      max: 300,
      markerValue: 100,
      activeColor: accent,
      semanticLabel: 'Volume',
      semanticFormatter: (v) => '${v.round()}%',
      onChangeStart: onChangeStart == null ? null : (_) => onChangeStart!(),
      onChangeEnd: onChangeEnd == null ? null : (_) => onChangeEnd!(),
      onChanged: onVolumeChanged,
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        final maxWidth = constraints.maxWidth;
        if (maxWidth < iconExtent + 24) {
          return SizedBox(width: maxWidth.isFinite ? maxWidth : _sliderWidth, child: slider);
        }
        final bounded = maxWidth.isFinite;
        final showBoost = isBoosted && (!bounded || maxWidth >= iconExtent + _sliderWidth + _boostLabelWidth);
        final sliderBox = SizedBox(width: _sliderWidth, child: slider);
        return Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            muteButton,
            if (bounded) Flexible(child: sliderBox) else sliderBox,
            if (showBoost)
              SizedBox(
                width: _boostLabelWidth,
                child: Text(
                  '${effectiveVol.round()}%',
                  maxLines: 1,
                  softWrap: false,
                  overflow: TextOverflow.fade,
                  textAlign: TextAlign.end,
                  style: const TextStyle(
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                    fontFeatures: [FontFeature.tabularFigures()],
                    color: DovoColors.boostBand,
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
