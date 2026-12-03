import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_player/dovo_player.dart' show isDefaultSubtitleStyle;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import '../../controllers/player_controller.dart';
import '../../controllers/providers.dart';
import '../dovo_player_actions.dart';
import '../player_picture.dart';

enum PlayerOptionsCategory {
  main,
  video,
  color,
  audio,
  subtitles,
  playback,
  shortcuts,
}

/// The player's Settings, the body of a bottom sheet opened with `isScrollControlled: false` and no
/// padding (the player's `PlayerSheet.settings`): its own [DovoSheetHeader] (back control on a
/// category, title, close) over one scroll view. The sheet gives the drag handle, surface and
/// safe areas; there is no card, close button or scroll of the panel's own beyond these.
///
/// The values are live: the content watches the player while the sheet is open. Switching category
/// starts the new one at the top, and the sheet's height follows the content smoothly.
class DovoPlayerOptionsPanel extends ConsumerStatefulWidget {
  /// Lists "E – Edit video" in the Keyboard Shortcuts cheat sheet (the player has an Edit action).
  final bool showEditShortcut;

  /// The category shown first.
  final PlayerOptionsCategory initialCategory;

  const DovoPlayerOptionsPanel({super.key, this.showEditShortcut = false, this.initialCategory = PlayerOptionsCategory.main});

  @override
  ConsumerState<DovoPlayerOptionsPanel> createState() => _DovoSettingsPanelState();
}

class _DovoSettingsPanelState extends ConsumerState<DovoPlayerOptionsPanel> {
  late PlayerOptionsCategory _category = widget.initialCategory;
  final ScrollController _scroll = ScrollController();

  static const TextStyle _valueStyle = TextStyle(
    fontSize: 13,
    fontWeight: FontWeight.w600,
    color: DovoColors.primaryLight,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _open(PlayerOptionsCategory category) {
    if (category == _category) return;
    // One scroll view for every category: back to the top before the new content lays out, so
    // nothing jumps or flashes at the old offset.
    if (_scroll.hasClients) _scroll.jumpTo(0);
    setState(() => _category = category);
  }

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildHeader(),
        Flexible(
          // Top-aligned: the header and the first rows stay put while the sheet grows or shrinks
          // to the new category.
          child: AnimatedSize(
            duration: DovoMotion.normal,
            curve: DovoMotion.curve,
            alignment: Alignment.topCenter,
            child: SingleChildScrollView(
              key: const ValueKey('player-settings-scroll'),
              controller: _scroll,
              padding: EdgeInsets.fromLTRB(
                DovoSpacing.page,
                0,
                DovoSpacing.page,
                DovoSpacing.page + dovoSheetBottomInset(context),
              ),
              // 12 pt under the header line, measured to what the first row or card draws.
              child: DovoSheetTopGap(child: Consumer(
                builder: (context, ref, _) {
                  final state = ref.watch(playerControllerProvider);
                  final playerCtrl = ref.read(playerControllerProvider.notifier);
                  return switch (_category) {
                    PlayerOptionsCategory.main => _buildMainMenu(state, playerCtrl),
                    PlayerOptionsCategory.video => _buildVideoMenu(state, playerCtrl),
                    PlayerOptionsCategory.color => _buildColorMenu(state, playerCtrl),
                    PlayerOptionsCategory.audio =>
                      _buildAudioMenu(state, playerCtrl, dynamics: ref.watch(playerAudioDynamicsProvider)),
                    PlayerOptionsCategory.subtitles => _buildSubtitlesMenu(state, playerCtrl),
                    PlayerOptionsCategory.playback => _buildPlaybackMenu(ref, state, playerCtrl),
                    PlayerOptionsCategory.shortcuts => _buildShortcutsMenu(),
                  };
                },
              )),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildHeader() {
    final title = switch (_category) {
      PlayerOptionsCategory.main => 'Settings',
      PlayerOptionsCategory.video => 'Video',
      PlayerOptionsCategory.color => 'Color Adjustments',
      PlayerOptionsCategory.audio => 'Audio & Equalizer',
      PlayerOptionsCategory.subtitles => 'Subtitles',
      PlayerOptionsCategory.playback => 'Playback & A-B Loop',
      PlayerOptionsCategory.shortcuts => 'Keyboard Shortcuts',
    };
    return DovoSheetHeader(
      title: title,
      closeSemanticLabel: 'Close settings',
      leading: _category == PlayerOptionsCategory.main
          ? null
          : DovoIconButton(
              icon: DovoIcons.back,
              size: 30,
              iconSize: 17,
              variant: DovoIconButtonVariant.toolbar,
              tooltip: 'Back',
              semanticLabel: 'Back to settings',
              onPressed: () => _open(PlayerOptionsCategory.main),
            ),
    );
  }

  /// A section title: [DovoSpacing.section] above ([DovoSpacing.sm] for the [first] one, right
  /// under the header) and [DovoSpacing.sm] to its content.
  Widget _section(String title, {String? value, bool first = false}) {
    return DovoSectionHeader(
      title,
      padding: EdgeInsets.fromLTRB(4, first ? DovoSpacing.sm : DovoSpacing.section, 4, DovoSpacing.sm),
      action: value == null
          ? null
          : Text(value, maxLines: 1, softWrap: false, overflow: TextOverflow.ellipsis, style: _valueStyle),
    );
  }

  Widget _buildMainMenu(PlayerState state, PlayerController playerCtrl) {
    final preset = _activePreset(state.audioFilter);
    final aspect = state.transform.aspectOverride ?? 'Auto';
    final loop = state.abLoop == null ? 'A-B loop off' : 'A-B loop on';

    Widget tile(IconData icon, String title, String subtitle, PlayerOptionsCategory category) {
      return DovoListTile(
        leading: DovoIconTile(icon),
        title: title,
        subtitle: subtitle,
        showChevron: true,
        onTap: () => _open(category),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        tile(DovoIcons.video, 'Video', 'Aspect $aspect · ${_hwdecLabel(playerCtrl.hwdecMode)} decoding',
            PlayerOptionsCategory.video),
        tile(DovoIcons.colour, 'Color', _isNeutral(state.adjust) ? 'Brightness, contrast, saturation' : 'Adjusted',
            PlayerOptionsCategory.color),
        tile(DovoIcons.equalizer, 'Audio & Equalizer',
            '${preset ?? 'Custom'} EQ · Delay ${_formatMs(state.audioDelay)}', PlayerOptionsCategory.audio),
        tile(
            DovoIcons.subtitles,
            'Subtitles',
            '${state.subtitleStyle.fontSize.round()} pt · Delay ${_formatMs(state.subtitleDelay)}',
            PlayerOptionsCategory.subtitles),
        tile(DovoIcons.playbackSpeed, 'Playback', '${formatPlaybackSpeed(state.speed)} · $loop',
            PlayerOptionsCategory.playback),
        tile(DovoIcons.keyboard, 'Keyboard Shortcuts', 'Hotkey cheat sheet', PlayerOptionsCategory.shortcuts),
      ],
    );
  }

  Widget _buildVideoMenu(PlayerState state, PlayerController playerCtrl) {
    final transform = state.transform;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _section('Aspect ratio', first: true),
        DovoSegmentedControl<String?>(
          value: transform.aspectOverride,
          options: const [
            DovoOption(value: null, label: 'Auto'),
            DovoOption(value: '16:9', label: '16:9'),
            DovoOption(value: '4:3', label: '4:3'),
            DovoOption(value: '2.35:1', label: '2.35:1'),
          ],
          onChanged: (aspect) => playerCtrl.setVideoTransform(transform.copyWith(aspectOverride: aspect)),
        ),
        _section('Hardware decoding'),
        DovoSegmentedControl<HwdecMode>(
          value: playerCtrl.hwdecMode,
          options: [
            for (final mode in HwdecMode.values) DovoOption(value: mode, label: _hwdecLabel(mode)),
          ],
          onChanged: (mode) {
            playerCtrl.setHwdec(mode);
            setState(() {});
          },
        ),
        _section('Zoom', value: '${(transform.zoom * 100).round()}%'),
        DovoSlider(
          value: transform.zoom.clamp(0.5, 3.0),
          min: 0.5,
          max: 3.0,
          divisions: 25,
          origin: 1.0,
          semanticLabel: 'Zoom',
          semanticFormatter: (v) => '${(v * 100).round()}%',
          onChanged: (zoom) => playerCtrl.setVideoTransform(transform.copyWith(zoom: zoom)),
        ),
      ],
    );
  }

  Widget _buildColorMenu(PlayerState state, PlayerController playerCtrl) {
    final adjust = state.adjust;
    final channels = <(String, double, VideoAdjust Function(double))>[
      ('Brightness', adjust.brightness, (v) => adjust.copyWith(brightness: v)),
      ('Contrast', adjust.contrast, (v) => adjust.copyWith(contrast: v)),
      ('Saturation', adjust.saturation, (v) => adjust.copyWith(saturation: v)),
      ('Gamma', adjust.gamma, (v) => adjust.copyWith(gamma: v)),
      ('Hue', adjust.hue, (v) => adjust.copyWith(hue: v)),
    ];
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (label, value, update) in channels) ...[
          _section(label, value: _signed(value.round()), first: label == channels.first.$1),
          DovoSlider(
            value: value.clamp(-100.0, 100.0),
            min: -100,
            max: 100,
            divisions: 200,
            origin: 0,
            semanticLabel: label,
            semanticFormatter: (v) => _signed(v.round()),
            onChanged: (v) => playerCtrl.setVideoAdjust(update(v)),
          ),
        ],
        const SizedBox(height: DovoSpacing.section),
        DovoButton.secondary(
          label: 'Reset colors',
          icon: DovoIcons.reset,
          expand: true,
          onPressed: _isNeutral(adjust) ? null : () => playerCtrl.setVideoAdjust(VideoAdjust.normal),
        ),
      ],
    );
  }

  Widget _buildAudioMenu(PlayerState state, PlayerController playerCtrl, {required bool dynamics}) {
    final filter = state.audioFilter;
    final activePreset = _activePreset(filter);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _section('Audio delay', value: _formatMs(state.audioDelay), first: true),
        DovoSlider(
          value: state.audioDelay.inMilliseconds.toDouble().clamp(-2000.0, 2000.0),
          min: -2000,
          max: 2000,
          divisions: 80,
          origin: 0,
          semanticLabel: 'Audio delay',
          semanticFormatter: (v) => '${v.round()} milliseconds',
          onChanged: (ms) => playerCtrl.setAudioDelay(Duration(milliseconds: ms.round())),
        ),
        _section('Equalizer presets'),
        DovoChipGroup(
          children: [
            for (final preset in AudioFilter.presets.keys)
              DovoChoiceChip(
                label: preset,
                selected: preset == activePreset,
                onTap: () => playerCtrl.setAudioFilters(filter.applyPreset(preset)),
              ),
          ],
        ),
        _section('10-band equalizer', value: activePreset ?? 'Custom'),
        _EqualizerBands(
          bands: filter.equalizerBands,
          onChanged: (bands) => playerCtrl.setAudioFilters(filter.copyWith(equalizerBands: bands)),
        ),
        // Night mode and loudness need dynamics filters this engine's build may lack; offered only
        // where they work.
        if (dynamics) ...[
          _section('Processing'),
          DovoSurface(
            color: DovoColors.surface,
            borderRadius: DovoRadius.controlAll,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                DovoSwitchRow(
                  title: 'Night mode',
                  subtitle: 'Softens loud peaks and lifts quiet dialogue',
                  value: filter.nightModeDrc,
                  onChanged: (on) => playerCtrl.setAudioFilters(filter.copyWith(nightModeDrc: on)),
                ),
                Container(
                  height: DovoBorders.width,
                  margin: const EdgeInsets.only(left: 12),
                  color: DovoColors.hairline,
                ),
                DovoSwitchRow(
                  title: 'Loudness normalization',
                  subtitle: 'Evens out volume at -16 LUFS',
                  value: filter.loudnessNormalization,
                  onChanged: (on) => playerCtrl.setAudioFilters(filter.copyWith(loudnessNormalization: on)),
                ),
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildSubtitlesMenu(PlayerState state, PlayerController playerCtrl) {
    final style = state.subtitleStyle;
    final tracks = state.tracks;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _section('Track', first: true),
        DovoDropdown<String>(
          value: tracks.selectedSubtitleTrackId ?? 'no',
          expand: true,
          icon: DovoIcons.subtitles,
          placeholder: 'Auto',
          options: [
            const DovoOption(value: 'no', label: 'Off'),
            for (final track in tracks.subtitleTracks) DovoOption(value: track.id, label: track.displayName),
          ],
          onChanged: playerCtrl.setSubtitleTrack,
        ),
        _section('Delay', value: _formatMs(state.subtitleDelay)),
        DovoSlider(
          value: state.subtitleDelay.inMilliseconds.toDouble().clamp(-5000.0, 5000.0),
          min: -5000,
          max: 5000,
          divisions: 200,
          origin: 0,
          semanticLabel: 'Subtitle delay',
          semanticFormatter: (v) => '${v.round()} milliseconds',
          onChanged: (ms) => playerCtrl.setSubtitleDelay(Duration(milliseconds: ms.round())),
        ),
        _section('Font size', value: '${style.fontSize.round()} pt'),
        DovoSlider(
          value: style.fontSize.clamp(24.0, 96.0),
          min: 24,
          max: 96,
          divisions: 72,
          semanticLabel: 'Subtitle font size',
          semanticFormatter: (v) => '${v.round()} points',
          onChanged: (size) => playerCtrl.setSubtitleStyle(style.copyWith(fontSize: size)),
        ),
        _section('Outline', value: '${style.borderSize.toStringAsFixed(1)} px'),
        DovoSlider(
          value: style.borderSize.clamp(0.0, 8.0),
          min: 0,
          max: 8,
          divisions: 16,
          semanticLabel: 'Subtitle outline',
          semanticFormatter: (v) => '${v.toStringAsFixed(1)} pixels',
          onChanged: (size) => playerCtrl.setSubtitleStyle(style.copyWith(borderSize: size)),
        ),
        _section('Text color'),
        DovoChipGroup(
          children: [
            for (final (label, color) in _subtitleColors)
              DovoChoiceChip(
                label: label,
                selected: style.fontColor == color,
                onTap: () => playerCtrl.setSubtitleStyle(style.copyWith(fontColor: color)),
              ),
          ],
        ),
        _section('Background'),
        DovoSegmentedControl<bool>(
          value: _hasBackground(style),
          options: const [
            DovoOption(value: false, label: 'None'),
            DovoOption(value: true, label: 'Dark box'),
          ],
          onChanged: (box) => playerCtrl.setSubtitleStyle(
            style.copyWith(backgroundColor: box ? _subtitleBox : SubtitleStyle.normal.backgroundColor),
          ),
        ),
        _section('Position', value: _positionLabel(style.verticalPosition)),
        DovoSlider(
          value: style.verticalPosition.toDouble().clamp(50.0, 100.0),
          min: 50,
          max: 100,
          divisions: 50,
          semanticLabel: 'Subtitle position',
          semanticFormatter: (v) => _positionLabel(v.round()),
          onChanged: (v) => playerCtrl.setSubtitleStyle(style.copyWith(verticalPosition: v.round())),
        ),
        const SizedBox(height: DovoSpacing.section),
        DovoButton.secondary(
          label: 'Reset subtitle style',
          icon: DovoIcons.reset,
          expand: true,
          onPressed: isDefaultSubtitleStyle(style) ? null : () => playerCtrl.setSubtitleStyle(SubtitleStyle.normal),
        ),
      ],
    );
  }

  /// Subtitle text colors: white (the default), yellow, cyan and light grey.
  static const List<(String, int)> _subtitleColors = [
    ('White', 0xFFFFFFFF),
    ('Yellow', 0xFFFFE14D),
    ('Cyan', 0xFF7FE6F2),
    ('Grey', 0xFFC8C8C8),
  ];

  /// The dark box behind subtitle text (black at about 63 %).
  static const int _subtitleBox = 0xA0000000;

  static bool _hasBackground(SubtitleStyle style) => (style.backgroundColor >> 24) & 0xFF != 0;

  static String _positionLabel(int position) => position >= 100 ? 'Bottom' : '${100 - position}% up';

  Widget _buildPlaybackMenu(WidgetRef ref, PlayerState state, PlayerController playerCtrl) {
    final loop = state.abLoop;
    final loopLabel = switch (loop) {
      null => 'Off',
      AbLoop(:final a, b: null) => 'A ${formatPlaybackDuration(a)}',
      AbLoop(:final a, :final b?) => '${formatPlaybackDuration(a)} – ${formatPlaybackDuration(b)}',
    };
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _section('Speed', value: formatPlaybackSpeed(state.speed), first: true),
        DovoSlider(
          value: state.speed.clamp(0.25, 3.0),
          min: 0.25,
          max: 3.0,
          divisions: 11,
          origin: 1.0,
          semanticLabel: 'Playback speed',
          semanticFormatter: formatPlaybackSpeed,
          onChanged: playerCtrl.setSpeed,
        ),
        if (context.isTouchPlatform) ...[
          _section('Double-tap to seek', value: '${ref.watch(doubleTapSeekProvider)}s'),
          DovoSegmentedControl<int>(
            value: ref.watch(doubleTapSeekProvider),
            options: [
              for (final seconds in SessionRepository.doubleTapSeekOptions)
                DovoOption(value: seconds, label: '${seconds}s'),
            ],
            onChanged: (seconds) => ref.read(doubleTapSeekProvider.notifier).set(seconds),
          ),
        ],
        _section('A-B loop', value: loopLabel),
        DovoButtonBar(
          reverseWhenStacked: false,
          children: [
            DovoButton.secondary(
              label: 'Set A',
              icon: DovoIcons.loopStart,
              onPressed: () => playerCtrl.setAbLoop(playerCtrl.currentPosition, null),
            ),
            DovoButton.secondary(
              label: 'Set B',
              icon: DovoIcons.loopEnd,
              onPressed: loop == null ? null : () => playerCtrl.setAbLoop(loop.a, playerCtrl.currentPosition),
            ),
            DovoButton.ghost(
              label: 'Clear',
              icon: DovoIcons.clear,
              onPressed: loop == null ? null : () => playerCtrl.setAbLoop(null, null),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildShortcutsMenu() {
    final apple = defaultTargetPlatform == TargetPlatform.macOS || defaultTargetPlatform == TargetPlatform.iOS;
    final shortcuts = <(List<String>, String)>[
      (['Space', 'K'], 'Play / Pause'),
      (['←', '→'], 'Seek 5 seconds'),
      (['J', 'L'], 'Seek 10 seconds'),
      (['↑', '↓'], 'Volume ±5%'),
      (['M'], 'Mute'),
      (['F'], 'Fullscreen'),
      (['T'], 'Always on top'),
      (['C'], 'Next subtitle track'),
      (['#'], 'Next audio track'),
      (['[', ']'], 'Speed ±0.1x'),
      (['I'], 'Stats for nerds'),
      (['P'], 'Queue'),
      (['O'], 'Open files'),
      if (widget.showEditShortcut) (['E'], 'Edit video'),
      ([apple ? '⌘ ,' : 'Ctrl ,'], 'Settings'),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        final keysWidth = (constraints.maxWidth * 0.4).clamp(0.0, 120.0);
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const SizedBox(height: 6),
            for (final (keys, description) in shortcuts)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
                child: Row(
                  children: [
                    SizedBox(
                      width: keysWidth,
                      child: Wrap(
                        spacing: 4,
                        runSpacing: 4,
                        children: [for (final key in keys) DovoBadge(key, color: DovoColors.textSecondary)],
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: Text(
                        description,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: DovoTextStyles.body,
                      ),
                    ),
                  ],
                ),
              ),
          ],
        );
      },
    );
  }

  static String _hwdecLabel(HwdecMode mode) => switch (mode) {
        HwdecMode.autoSafe => 'Auto-safe',
        HwdecMode.auto => 'Auto',
        HwdecMode.no => 'Software',
      };

  static bool _isNeutral(VideoAdjust a) =>
      a.brightness == 0 && a.contrast == 0 && a.saturation == 0 && a.gamma == 0 && a.hue == 0;

  static String _signed(int value) => value > 0 ? '+$value' : '$value';

  static String _formatMs(Duration d) => '${_signed(d.inMilliseconds)} ms';

  static String? _activePreset(AudioFilter filter) {
    final bands = filter.equalizerBands;
    for (final MapEntry(key: name, value: gains) in AudioFilter.presets.entries) {
      if (gains.length != bands.length) continue;
      var matches = true;
      for (var i = 0; i < gains.length && matches; i++) {
        matches = (bands[i].gain - gains[i]).abs() < 0.05;
      }
      if (matches) return name;
    }
    return null;
  }
}

class _EqualizerBands extends StatelessWidget {
  const _EqualizerBands({required this.bands, required this.onChanged});

  final List<EqualizerBand> bands;
  final ValueChanged<List<EqualizerBand>> onChanged;

  static const TextStyle _labelStyle = TextStyle(
    fontSize: 11,
    fontWeight: FontWeight.w500,
    color: DovoColors.textMuted,
    fontFeatures: [FontFeature.tabularFigures()],
  );

  Widget _label(String text, {Color? color}) {
    return SizedBox(
      height: 18,
      child: FittedBox(
        fit: BoxFit.scaleDown,
        child: Text(text, maxLines: 1, style: color == null ? _labelStyle : _labelStyle.copyWith(color: color)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 172,
      child: Row(
        children: [
          for (var i = 0; i < bands.length; i++)
            Expanded(
              child: Column(
                children: [
                  _label(
                    _gainLabel(bands[i].gain),
                    color: bands[i].gain.abs() >= 0.5 ? DovoColors.primaryLight : null,
                  ),
                  const SizedBox(height: 4),
                  Expanded(
                    child: DovoSlider(
                      axis: Axis.vertical,
                      value: bands[i].gain.clamp(-12.0, 12.0),
                      min: -12,
                      max: 12,
                      divisions: 48,
                      origin: 0,
                      semanticLabel: '${bands[i].label} hertz',
                      semanticFormatter: (v) => '${v.toStringAsFixed(1)} decibels',
                      onChanged: (gain) {
                        final updated = List<EqualizerBand>.of(bands);
                        updated[i] = bands[i].copyWith(gain: gain);
                        onChanged(updated);
                      },
                    ),
                  ),
                  const SizedBox(height: 4),
                  _label(bands[i].label),
                ],
              ),
            ),
        ],
      ),
    );
  }

  static String _gainLabel(double gain) {
    final rounded = gain.round();
    return rounded > 0 ? '+$rounded' : '$rounded';
  }
}
