// OWNER: CORE-03
//
// Project settings (ARCH §6.1): canvas, frame rate, background, audio sample rate.

import 'package:meta/meta.dart';

import 'package:dovo_render/plan.dart';

/// What fills the canvas behind the main lane.
@immutable
sealed class BackgroundSpec {
  const BackgroundSpec();

  /// Opaque black.
  static const BackgroundSpec black = SolidBackground(0xFF000000);
}

/// A solid colour background.
final class SolidBackground extends BackgroundSpec {
  /// Creates a solid background of ARGB [color].
  const SolidBackground(this.color);

  /// ARGB colour (alpha is ignored; the canvas is opaque).
  final int color;

  /// A copy with the given colour.
  SolidBackground copyWith({int? color}) => SolidBackground(color ?? this.color);

  @override
  bool operator ==(Object other) => other is SolidBackground && other.color == color;

  @override
  int get hashCode => color.hashCode;
}

/// A blurred, canvas-filling copy of each main-lane clip behind it (lowered to `#bd` layers).
final class BlurOfMainBackground extends BackgroundSpec {
  /// Creates a blurred background with blur [radius] in [0, 1].
  const BlurOfMainBackground(this.radius);

  /// Blur amount in [0, 1] (same scale as `DetailFx.blur`).
  final double radius;

  /// A copy with the given radius.
  BlurOfMainBackground copyWith({double? radius}) => BlurOfMainBackground(radius ?? this.radius);

  @override
  bool operator ==(Object other) => other is BlurOfMainBackground && other.radius == radius;

  @override
  int get hashCode => radius.hashCode;
}

/// Settings shared by the whole project (history-tracked, part of `Timeline`).
@immutable
final class ProjectSettings {
  /// Creates settings; the default is 16:9 1080p at 30 fps on black, 48 kHz audio.
  const ProjectSettings({
    this.canvas = const CanvasSpec(),
    this.frameRate = FrameRate.fps30,
    this.background = BackgroundSpec.black,
    this.audioSampleRate = 48000,
  });

  /// Canvas.
  final CanvasSpec canvas;

  /// Project frame rate (integer, D-03).
  final FrameRate frameRate;

  /// Background.
  final BackgroundSpec background;

  /// Audio sample rate (48,000 in v1).
  final int audioSampleRate;

  /// A copy with the given fields replaced.
  ProjectSettings copyWith({CanvasSpec? canvas, FrameRate? frameRate, BackgroundSpec? background, int? audioSampleRate}) =>
      ProjectSettings(
        canvas: canvas ?? this.canvas,
        frameRate: frameRate ?? this.frameRate,
        background: background ?? this.background,
        audioSampleRate: audioSampleRate ?? this.audioSampleRate,
      );

  @override
  bool operator ==(Object other) =>
      other is ProjectSettings &&
      other.canvas == canvas &&
      other.frameRate == frameRate &&
      other.background == background &&
      other.audioSampleRate == audioSampleRate;

  @override
  int get hashCode => Object.hash(canvas, frameRate, background, audioSampleRate);
}
