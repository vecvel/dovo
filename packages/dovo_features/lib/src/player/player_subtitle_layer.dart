// libmpv's picture with the colors the viewport draws over it (iOS's software output has no video
// equalizer) and, while those colors are tinted, the subtitles drawn by the player above the tint:
// libass would burn them into the picture, so they would be tinted along with it.

import 'dart:async';
import 'dart:math' as math;

import 'package:dovo_data/domain.dart';
import 'package:dovo_playback/dovo_playback.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart' show DovoFonts, DovoMotion;
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../controllers/providers.dart';
import 'player_controls_inset.dart';
import 'player_picture.dart';

/// ffmpeg's names for picture subtitles (Blu-ray, DVD, DVB): libmpv reports no text for them, so
/// the player can't draw them and leaves them to libmpv even while the colors are tinted.
const Set<String> _pictureSubtitleCodecs = {
  'hdmv_pgs_subtitle',
  'pgs',
  'dvd_subtitle',
  'dvdsub',
  'dvb_subtitle',
  'dvbsub',
  'dvb_teletext',
  'xsub',
};

/// Whether every subtitle selected in [tracks] (primary and secondary) is text the player can
/// draw. A track it can't find (none, `auto`) counts as text: there is nothing else to show.
bool playerSubtitlesAreText(TrackSelection tracks) {
  bool isText(String? id) {
    if (id == null) return true;
    for (final t in tracks.subtitleTracks) {
      if (t.id == id) return !_pictureSubtitleCodecs.contains(t.codec?.toLowerCase());
    }
    return true;
  }

  return isText(tracks.selectedSubtitleTrackId) && isText(tracks.selectedSecondarySubtitleTrackId);
}

/// Whether the player draws the subtitles itself, above the colors, instead of libmpv: only
/// where the viewport tints libmpv's picture ([viewportDrawsColors]), libmpv would otherwise burn
/// them into it ([engineDrawsSubtitles], libass), the colors aren't neutral, and the subtitles are
/// text. At neutral colors libmpv keeps drawing them, with every bit of the file's styling.
bool playerDrawsSubtitlesOverColors({
  required bool viewportDrawsColors,
  required bool engineDrawsSubtitles,
  required VideoAdjust adjust,
  required TrackSelection tracks,
}) =>
    viewportDrawsColors && engineDrawsSubtitles && !isNeutralVideoAdjust(adjust) && playerSubtitlesAreText(tracks);

/// The one owner of an engine's [PlaybackEngine.setEngineDrawsSubtitles] while pictures draw the
/// subtitles: every mounted [PlayerMpvPicture] that draws them counts once. The engine is told to
/// stop at the first and to draw them again only when the last one lets go, so a picture that
/// leaves (a player popped off another one, a remount whose new picture mounts before the old one
/// is disposed) never hands them back to libmpv while another picture still draws them.
class _EngineSubtitleOwners {
  _EngineSubtitleOwners(this._engine);

  final PlaybackEngine _engine;
  final Set<Object> _drawing = {};

  static final Expando<_EngineSubtitleOwners> _byEngine = Expando('engine subtitle owners');

  static _EngineSubtitleOwners of(PlaybackEngine engine) =>
      _byEngine[engine] ??= _EngineSubtitleOwners(engine);

  /// Records whether [owner] draws the subtitles; tells the engine only when that changes whether
  /// any picture does.
  void set(Object owner, {required bool draws}) {
    final engineDrew = _drawing.isEmpty;
    if (draws) {
      _drawing.add(owner);
    } else {
      _drawing.remove(owner);
    }
    final engineDraws = _drawing.isEmpty;
    if (engineDraws != engineDrew) unawaited(_engine.setEngineDrawsSubtitles(engineDraws));
  }
}

/// libmpv's picture ([child]) drawn with [adjust]'s colors, and above it, outside the color
/// filter, the subtitle layer. While [drawsSubtitles] the layer shows the subtitle text in
/// [subtitleStyle] and the engine is told not to draw it (see
/// [PlaybackEngine.setEngineDrawsSubtitles]); otherwise the layer is empty and libmpv draws them.
/// Several pictures can be mounted at once (a player pushed over another): libmpv draws them
/// again only once none of them does.
/// The tree is the same either way, so a color change never remounts the video surface.
class PlayerMpvPicture extends ConsumerStatefulWidget {
  const PlayerMpvPicture({
    super.key,
    required this.adjust,
    required this.drawsSubtitles,
    required this.subtitleStyle,
    required this.fit,
    required this.child,
    this.subtitles,
    this.initialSubtitles = const [],
    this.videoRect,
  });

  /// The colors drawn over the picture (neutral where libmpv applies them itself).
  final VideoAdjust adjust;

  /// Whether this draws the subtitles (see [playerDrawsSubtitlesOverColors]).
  final bool drawsSubtitles;

  final SubtitleStyle subtitleStyle;

  /// How [child] fits the frame in the box (the subtitles follow the frame, as libmpv's would).
  final BoxFit fit;

  final Widget child;

  /// libmpv's subtitle text as it changes: the primary line, then the secondary one.
  final Stream<List<String>>? subtitles;

  /// The text showing when this mounts.
  final List<String> initialSubtitles;

  /// The video frame's size (media_kit's `VideoController.rect`); null fills the box.
  final ValueListenable<Rect?>? videoRect;

  @override
  ConsumerState<PlayerMpvPicture> createState() => _PlayerMpvPictureState();
}

class _PlayerMpvPictureState extends ConsumerState<PlayerMpvPicture> {
  late final _EngineSubtitleOwners _owners;
  StreamSubscription<List<String>>? _subscription;
  late List<String> _lines = widget.initialSubtitles;

  @override
  void initState() {
    super.initState();
    _owners = _EngineSubtitleOwners.of(ref.read(playbackEngineProvider));
    _listen();
    if (widget.drawsSubtitles) _owners.set(this, draws: true);
  }

  @override
  void didUpdateWidget(PlayerMpvPicture oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.subtitles != widget.subtitles) {
      _subscription?.cancel();
      _lines = widget.initialSubtitles;
      _listen();
    }
    if (oldWidget.drawsSubtitles != widget.drawsSubtitles) _owners.set(this, draws: widget.drawsSubtitles);
  }

  @override
  void dispose() {
    _subscription?.cancel();
    // Leaving the player while it draws them: libmpv takes them back, unless another picture
    // still draws them.
    _owners.set(this, draws: false);
    super.dispose();
  }

  void _listen() {
    _subscription = widget.subtitles?.listen((lines) {
      _lines = lines;
      // Kept while libmpv draws them, so the layer shows the current line the moment it takes over.
      if (mounted && widget.drawsSubtitles) setState(() {});
    });
  }

  @override
  Widget build(BuildContext context) => Stack(
        fit: StackFit.passthrough,
        children: [
          PlayerColorAdjust(adjust: widget.adjust, child: widget.child),
          Positioned.fill(
            child: IgnorePointer(
              child: PlayerSubtitleLayer(
                key: const ValueKey('player-subtitle-layer'),
                lines: widget.drawsSubtitles ? _lines : const [],
                style: widget.subtitleStyle,
                fit: widget.fit,
                videoRect: widget.videoRect,
                controlsInset: PlayerControlsInset.of(context),
              ),
            ),
          ),
        ],
      );
}

/// Subtitle text drawn the way libmpv draws it in [style] (its `sub-*` options): sizes in scaled
/// pixels of a 720-pixel-high frame, the primary line at the bottom margin moved up by the
/// position, the secondary one at the top, centered, with outline, shadow and the optional box.
/// The frame is where [fit] puts the video in the box. Empty without [lines].
///
/// While the player's controls cover the bottom [controlsInset] points of the box (the screen), the
/// primary line moves up by as much as they cover of the frame, as the native engine's subtitles
/// do on iOS, and drops back as they fade; a frame that ends above them (portrait) stays put.
class PlayerSubtitleLayer extends StatelessWidget {
  const PlayerSubtitleLayer({
    super.key,
    required this.lines,
    required this.style,
    required this.fit,
    this.videoRect,
    this.controlsInset = 0,
  });

  final List<String> lines;
  final SubtitleStyle style;
  final BoxFit fit;
  final ValueListenable<Rect?>? videoRect;
  final double controlsInset;

  /// libass sizes a font by its ascent plus descent, Flutter by its em: Figtree's are 1201 and
  /// 1000 units.
  static const double emPerFontSize = 1000 / 1201;

  /// libmpv's default `sub-margin-x` and `sub-margin-y`, in scaled pixels.
  static const double marginX = 25, marginY = 22;

  /// The frame height libmpv's subtitle sizes are given for.
  static const double referenceHeight = 720;

  static const Color _shadowColor = Color(0x80000000);

  String _line(int i) => i < lines.length ? lines[i].trim() : '';

  @override
  Widget build(BuildContext context) {
    final primary = _line(0), secondary = _line(1);
    if (primary.isEmpty && secondary.isEmpty) return const SizedBox.expand();
    final rect = videoRect;
    if (rect == null) return _frame(null);
    return ValueListenableBuilder<Rect?>(valueListenable: rect, builder: (context, r, _) => _frame(r));
  }

  Widget _frame(Rect? video) => LayoutBuilder(builder: (context, constraints) {
        final box = constraints.biggest;
        final size = video == null || video.isEmpty ? null : video.size;
        final frame = size == null
            ? Offset.zero & box
            : Alignment.center.inscribe(applyBoxFit(fit, size, box).destination, Offset.zero & box);
        final lift = math.max(0.0, frame.bottom - (box.height - controlsInset));
        return Stack(
          children: [
            Positioned.fromRect(rect: frame, child: _text(frame.size, lift)),
          ],
        );
      });

  Widget _text(Size frame, double lift) {
    final k = frame.height / referenceHeight;
    final scale = style.scale <= 0 ? 1.0 : style.scale;
    final fontSize = style.fontSize * scale * k * emPerFontSize;
    final border = style.borderSize * scale * k;
    final shadow = style.shadowOffset * scale * k;
    final family = style.fontFamily == const SubtitleStyle().fontFamily ? DovoFonts.family : style.fontFamily;
    final hasBox = (style.backgroundColor >> 24) & 0xFF != 0;
    final y = 1 - 2 * (100 - style.verticalPosition.clamp(0, 100)) / 100;

    Widget line(String text) {
      final base = TextStyle(fontFamily: family, fontSize: fontSize, height: 1.2, fontWeight: FontWeight.w400);
      Widget glyphs(Color color, {bool outline = false, bool paintOnly = true}) {
        final glyphs = Text(
          text,
          key: paintOnly ? null : const ValueKey('player-subtitle-text'),
          textAlign: TextAlign.center,
          textScaler: TextScaler.noScaling,
          style: outline
              ? base.copyWith(
                  foreground: Paint()
                    ..style = PaintingStyle.stroke
                    ..strokeWidth = border * 2
                    ..strokeJoin = StrokeJoin.round
                    ..color = color,
                )
              : base.copyWith(color: color),
        );
        // The shadow and outline copies are paint only; screen readers get the text once.
        return paintOnly ? ExcludeSemantics(child: glyphs) : glyphs;
      }

      // Back to front, as libass draws them: the shadow of the outlined text, the outline, the text.
      Widget painted = Stack(
        children: [
          if (shadow > 0)
            Transform.translate(
              offset: Offset(shadow, shadow),
              child: Stack(
                children: [
                  if (border > 0) glyphs(_shadowColor, outline: true),
                  glyphs(_shadowColor),
                ],
              ),
            ),
          if (border > 0) glyphs(Color(style.borderColor), outline: true),
          glyphs(Color(style.fontColor), paintOnly: false),
        ],
      );
      if (hasBox) {
        painted = DecoratedBox(
          decoration: BoxDecoration(color: Color(style.backgroundColor)),
          child: Padding(padding: EdgeInsets.all(border > 0 ? border : fontSize * 0.08), child: painted),
        );
      }
      return painted;
    }

    final primary = _line(0), secondary = _line(1);
    return Padding(
      padding: EdgeInsets.symmetric(horizontal: marginX * k, vertical: marginY * k),
      child: Stack(
        children: [
          if (secondary.isNotEmpty)
            Align(
              key: const ValueKey('player-subtitle-secondary'),
              alignment: Alignment.topCenter,
              child: line(secondary),
            ),
          if (primary.isNotEmpty)
            TweenAnimationBuilder<double>(
              tween: Tween(end: lift),
              duration: DovoMotion.slow,
              curve: DovoMotion.curve,
              builder: (context, up, child) => Transform.translate(offset: Offset(0, -up), child: child),
              child: Align(
                key: const ValueKey('player-subtitle-primary'),
                alignment: Alignment(0, y),
                child: line(primary),
              ),
            ),
        ],
      ),
    );
  }
}
