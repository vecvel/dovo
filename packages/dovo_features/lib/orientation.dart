/// Screen orientation ownership for screens outside `dovo_features` (the editor opens over the
/// player and must hand the orientation back correctly). Entry point:
/// `package:dovo_features/orientation.dart`.
library dovo_features_orientation;

export 'src/player/screen_orientation_policy.dart' show OrientationMode, ScreenOrientationPolicy;
