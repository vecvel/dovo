// The image engine as dovo_photo reaches it (ENGINE_TODO §3D): the photo tools and the photo editor
// open, preview and save pictures through the core. The app root provides the device's engine.

import 'package:dovo_render/image.dart' show ImageEngine;
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The image engine (opening, previewing and saving pictures through the core): null where the
/// app has none. The app root provides the device's.
final imageEngineProvider = Provider<ImageEngine?>((ref) => null, name: 'imageEngineProvider');
