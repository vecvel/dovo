import 'package:dovo_features/src/more/about/dovo_licences_screen.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('iPhone and iPad list only what the iOS app ships', () {
    final names = bundledNoticesFor(TargetPlatform.iOS).map((n) => n.name).toSet();
    for (final androidOnly in ['AndroidX Media3', 'PdfBox-Android', 'Bouncy Castle']) {
      expect(names, isNot(contains(androidOnly)), reason: '$androidOnly is Android only');
    }
    for (final libmpv in ['mpv', 'FFmpeg', 'libass', 'FriBidi', 'HarfBuzz']) {
      expect(names, isNot(contains(libmpv)), reason: 'libmpv is not in the iOS app');
    }
    expect(names, isNot(contains('SQLite')), reason: 'iOS uses the OS SQLite');
    expect(
        names,
        containsAll(
            ['whisper.cpp and ggml', 'dav1d', 'Adobe font data (CFF, AFM, glyph list)', 'Unicode Character Database']));
  });

  test('Android keeps its own notices', () {
    final names = bundledNoticesFor(TargetPlatform.android).map((n) => n.name).toSet();
    expect(names, containsAll(['AndroidX Media3', 'PdfBox-Android', 'Bouncy Castle', 'mpv', 'SQLite']));
  });

  test('package licences of other platforms are left out', () {
    expect(packageShipsOn('path_provider_android', TargetPlatform.iOS), isFalse);
    expect(packageShipsOn('media_kit_libs_android_video', TargetPlatform.iOS), isFalse);
    expect(packageShipsOn('media_kit_libs_linux', TargetPlatform.iOS), isFalse);
    expect(packageShipsOn('url_launcher_windows', TargetPlatform.iOS), isFalse);
    expect(packageShipsOn('url_launcher_web', TargetPlatform.iOS), isFalse);
    expect(packageShipsOn('window_manager', TargetPlatform.iOS), isFalse);
    expect(packageShipsOn('path_provider_foundation', TargetPlatform.iOS), isTrue);
    expect(packageShipsOn('flutter_riverpod', TargetPlatform.iOS), isTrue);
    expect(packageShipsOn('path_provider_android', TargetPlatform.android), isTrue);
  });
}
