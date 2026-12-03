// OWNER: INT-101
//
// The tools of the Still Photo Mode tray and the route of its open panel (VED plan §6.1, §6.2).
// The photo screen is not the timeline: these tools never join the timeline's tool strip.

import 'package:dovo_editor_core/beauty.dart' show BeautyCategory;
import 'package:flutter/foundation.dart';

/// A tool of the Still Photo Mode tray (VED plan §6.1, BUILD_PLAN VED-01).
///
/// Tools are gated by capabilities and build flags and are hidden, not disabled (ARCH v1.2 §3):
/// [beauty] needs `DOVO_BEAUTY` (and, at runtime, the Beauty pack, V2-14).
///
/// See VED plan §6.1, ARCH v1.2 §6.1.
enum PhotoToolId {
  /// Crop, straighten, horizon and keystone (VED-09).
  crop,

  /// Pro tone (VED-06).
  tone,

  /// The 8-band HSL mixer (VED-07).
  hsl,

  /// RGB and channel curves (VED-08).
  curves,

  /// Beauty & Retouching (VED-26; `DOVO_BEAUTY`).
  beauty,

  /// Selective masks and local adjustments (VED-10).
  masks,

  /// Text, stickers and borders (VED-11).
  text,

  /// Photo presets (VED-12).
  presets;

  /// The tray order of VED plan §6.1.
  static const List<PhotoToolId> trayOrder = values;

  /// Whether this tool exists only with `DOVO_BEAUTY` on.
  bool get needsBeauty => this == PhotoToolId.beauty;

  /// The tray of a build: with [beauty] off the Beauty tool is absent (hidden, not disabled).
  static List<PhotoToolId> tray({required bool beauty}) =>
      [for (final tool in trayOrder) if (beauty || !tool.needsBeauty) tool];
}

/// The panel of the Still Photo Mode screen: one tray tool of the open photo (VED-01). Stills have
/// no timeline item, so the photo screen hosts these routes itself.
///
/// See VED plan §6.1, ARCH v1.2 §6.1.
@immutable
final class PhotoToolRoute {
  /// Creates the route; [beautyCategory] is the open tab of the [PhotoToolId.beauty] tool.
  const PhotoToolRoute(this.tool, {this.beautyCategory = BeautyCategory.faceShape});

  /// The tray tool.
  final PhotoToolId tool;

  /// The open beauty tab (meaningful for [PhotoToolId.beauty] only).
  final BeautyCategory beautyCategory;

  /// This route with the beauty tab [category].
  PhotoToolRoute withBeautyCategory(BeautyCategory category) => PhotoToolRoute(tool, beautyCategory: category);

  @override
  bool operator ==(Object other) =>
      other is PhotoToolRoute &&
      other.tool == tool &&
      (tool != PhotoToolId.beauty || other.beautyCategory == beautyCategory);

  @override
  int get hashCode => tool == PhotoToolId.beauty ? Object.hash(tool, beautyCategory) : tool.hashCode;

  @override
  String toString() =>
      tool == PhotoToolId.beauty ? 'PhotoToolRoute(${tool.name}, ${beautyCategory.name})' : 'PhotoToolRoute(${tool.name})';
}
