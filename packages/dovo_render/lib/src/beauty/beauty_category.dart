// The category tabs of Beauty & Retouching (VED plan §6.2), shared by the video editor's clip
// inspector and the photo editor's Beauty tool, so it lives here below both.

/// A category tab of the Beauty & Retouching inspector (VED plan §6.2, BUILD_PLAN VED-26).
///
/// See VED plan §6.2.
enum BeautyCategory {
  /// Face shape and slimming.
  faceShape,

  /// Eyes and eyebrows.
  eyesBrows,

  /// Nose and lips.
  noseLips,

  /// Skin retouching and teeth.
  skin,

  /// Virtual makeup and appearance.
  makeup,

  /// Body reshaping.
  body,

  /// Filters, portrait bokeh and stickers.
  filters,

  /// Beauty presets and automatic enhancement.
  presets,
}
