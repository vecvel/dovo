// OWNER: INT-101
//
// Public barrel of dovo_ai's face tracking (ARCH v1.2 §4.3, §6.4): trackers, model paths and video
// sampling over the Pigeon surface of VED-16 (lib/src/pigeon/ stays private). Rule 21: models load
// only from the paths the caller gives.

library;

export 'src/faces/face_tracker.dart';
export 'src/faces/models.dart';
export 'src/faces/video_sampler.dart';
