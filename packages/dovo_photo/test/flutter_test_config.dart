// Every test here runs with the live preview's GPU resize loaded, as the app has it once a tool
// opens. The package's own tests bundle its shader without the package's name.

import 'dart:async';

import 'package:dovo_photo/tools.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  await loadQuickLiveResizer(asset: 'shaders/quick_resample.frag');
  await testMain();
}
