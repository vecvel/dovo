import 'package:flutter/foundation.dart';

/// Whether the platform runs the editors (iOS and Android; desktop hides them, v1.1 D-17).
bool editorPlatform(TargetPlatform platform) => platform == TargetPlatform.iOS || platform == TargetPlatform.android;
