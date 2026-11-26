// OWNER: HYB-01

/// The platform view hosting a native player's `AVPlayerLayer` (creation params
/// `{playerId: int, gravity: String}`).
const String avPlayerSurfaceViewType = 'dovo/avplayer_surface';

/// The platform view hosting an `AVRoutePickerView` (creation params `{tint: int ARGB}`).
const String airPlayButtonViewType = 'dovo/airplay_button';

/// The video gravities the surface and `AvPlayerHostApi.setGravity` accept: `aspect` (fit),
/// `fill` (stretch) and `cover` (crop).
const List<String> avPlayerGravities = ['aspect', 'fill', 'cover'];
