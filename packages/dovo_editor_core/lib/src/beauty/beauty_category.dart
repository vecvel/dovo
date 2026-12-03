// OWNER: INT-101
//
// The category tabs of Beauty & Retouching (VED plan §6.2), shared by the video editor's clip
// inspector and the photo editor's Beauty tool, so it lives here below both.

/// A category tab of the Beauty & Retouching inspector (VED plan §6.2, BUILD_PLAN VED-26).
///
/// See VED plan §6.2.
enum BeautyCategory {
  /// Face shape and slimming (VED-20).
  faceShape,

  /// Eyes and eyebrows (VED-21).
  eyesBrows,

  /// Nose and lips (VED-22).
  noseLips,

  /// Skin retouching and teeth (VED-23).
  skin,

  /// Virtual makeup and appearance (VED-24).
  makeup,

  /// Body reshaping (VED-25).
  body,

  /// Filters, portrait bokeh and stickers (VED-34).
  filters,

  /// Beauty presets and automatic enhancement (VED-28).
  presets,
}
