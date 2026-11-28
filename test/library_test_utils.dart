import 'dart:io';

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_player/dovo_player.dart';
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

const String longTitle =
    'An Extraordinarily Long Episode Title That Keeps Going Well Past Any Reasonable Width '
    '[2160p HDR10+ Dolby Vision Atmos]';

String joinPath(List<String> parts) => parts.join(Platform.pathSeparator);

class LibraryTestEnv {
  LibraryTestEnv._(this.prefs, this.session, this.library, this.engine);

  final SharedPreferences prefs;
  final SessionRepository session;
  final LibraryRepository library;
  final FakePlaybackEngine engine;

  static Future<LibraryTestEnv> create({LibraryStorage? storage}) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final engine = FakePlaybackEngine();
    await engine.initialize();
    return LibraryTestEnv._(
      prefs,
      SessionRepository(prefs),
      LibraryRepository(prefs, storage: storage ?? LibraryStorage(isMobile: false)),
      engine,
    );
  }

  List<Override> get overrides => [
        playbackEngineProvider.overrideWithValue(engine),
        sessionRepositoryProvider.overrideWithValue(session),
        libraryRepositoryProvider.overrideWithValue(library),
      ];

  Future<void> dispose() => engine.dispose();
}

class TestSurface {
  const TestSurface(this.size, this.textScale, {this.padding = EdgeInsets.zero});

  final Size size;
  final double textScale;

  /// Simulated safe-area insets (notch / home indicator), in logical pixels.
  final EdgeInsets padding;

  @override
  String toString() => '${size.width.toInt()}x${size.height.toInt()} @${textScale}x';
}

const _phonePortrait = EdgeInsets.only(top: 47, bottom: 34);
const _phoneLandscape = EdgeInsets.only(left: 47, right: 47, bottom: 21);

final List<TestSurface> librarySurfaces = [
  for (final scale in [1.0, 1.35]) ...[
    TestSurface(const Size(320, 568), scale, padding: const EdgeInsets.only(top: 20)),
    TestSurface(const Size(375, 667), scale, padding: const EdgeInsets.only(top: 20)),
    TestSurface(const Size(402, 874), scale, padding: _phonePortrait),
    TestSurface(const Size(874, 402), scale, padding: _phoneLandscape),
    TestSurface(const Size(1280, 800), scale),
  ],
];

void useSurface(WidgetTester tester, TestSurface surface) {
  tester.view.physicalSize = surface.size;
  tester.view.devicePixelRatio = 1.0;
  tester.view.padding = FakeViewPadding(
    left: surface.padding.left,
    top: surface.padding.top,
    right: surface.padding.right,
    bottom: surface.padding.bottom,
  );
  tester.view.viewPadding = tester.view.padding;
  addTearDown(tester.view.reset);
}

/// Combines [overrides] using last-write-wins per provider (Riverpod 3 asserts on duplicates).
List<Override> mergeTestOverrides(Iterable<Override> overrides) {
  final seen = <Object, int>{};
  final out = <Override>[];
  for (final override in overrides) {
    final idx = seen[override.origin];
    if (idx != null) {
      out[idx] = override;
    } else {
      seen[override.origin] = out.length;
      out.add(override);
    }
  }
  return out;
}

Widget libraryTestApp(
  LibraryTestEnv env,
  Widget home, {
  double textScale = 1.0,
  TargetPlatform platform = TargetPlatform.iOS,
  List<Override> overrides = const [],
}) {
  return ProviderScope(
    overrides: mergeTestOverrides([...env.overrides, ...overrides]),
    child: MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: DovoTheme.darkTheme.copyWith(platform: platform),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.linear(textScale)),
        child: child!,
      ),
      home: home,
    ),
  );
}

/// Pumps frames without settling (spinners animate forever).
Future<void> pumpFrames(WidgetTester tester, {int count = 6}) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

MediaRef localRef(String path) => LibraryRepository.mediaRefForFile(path);

MediaRef remoteRef(String url) => MediaUrl.tryParse(url)!;

/// History, resume points, video playlists and folders full of very long names.
Future<void> seedLibrary(LibraryTestEnv env, {required String existingDir}) async {
  final history = <MediaRef>[
    for (var i = 1; i <= 9; i++)
      localRef(joinPath([existingDir, 'Season 1', 'Show.S01E0$i.$longTitle.mkv'])),
    remoteRef('https://streaming.example-video-host-with-a-very-long-domain-name.com/live/channel/master.m3u8'),
    localRef(joinPath(['/Volumes', 'Gone', 'Missing Movie $longTitle.mp4'])),
  ];
  for (final media in history.reversed) {
    await env.library.recordPlayed(media);
  }
  for (var i = 0; i < 6; i++) {
    await env.session.saveResumePosition(
      history[i].id,
      Duration(minutes: 5 + i * 7),
      const Duration(minutes: 52),
    );
  }
  for (final name in ['Weekend Anime Marathon With An Absurdly Long Video Playlist Name That Never Ends', 'Docs', 'Empty']) {
    await env.library.createVideoPlaylist(name);
  }
  await env.library.addToVideoPlaylist('Docs', history.take(4).toList());
  await env.library.addToVideoPlaylist(
    'Weekend Anime Marathon With An Absurdly Long Video Playlist Name That Never Ends',
    history,
  );
  await env.library.addFolder(existingDir);
  await env.library.addFolder(joinPath(['/Volumes', 'Media Drive With A Long Name', 'Movies', 'Collections', longTitle]));
}

/// A folder tree with nested folders and long-named videos.
Directory createMediaTree() {
  final root = Directory.systemTemp.createTempSync('dovo_library_test_');
  final season = Directory(joinPath([root.path, 'Season 1']))..createSync();
  Directory(joinPath([root.path, 'Extras With A Folder Name That Is Far Too Long To Fit On Any Phone Screen']))
      .createSync();
  Directory(joinPath([root.path, 'Empty Folder'])).createSync();
  for (var i = 1; i <= 9; i++) {
    File(joinPath([season.path, 'Show.S01E0$i.$longTitle.mkv'])).writeAsStringSync('x');
  }
  for (var i = 1; i <= 24; i++) {
    File(joinPath([root.path, 'Movie $i - $longTitle.mp4'])).writeAsStringSync('x');
  }
  return root;
}

/// Taps the Home tab [tab] the way a person reaches it: a page scrolled far enough to fold the
/// quick-return header (with its tab strip) away is pulled back a little first, and a tab past the
/// edge of a narrow screen is brought in by scrolling only the strip sideways (scrolling the page
/// to it would fold the header again).
Future<void> tapHomeTab(WidgetTester tester, HomeTab tab) async {
  final pill = find.byKey(homeTabKey(tab));
  final size = tester.view.physicalSize / tester.view.devicePixelRatio;
  for (var i = 0; i < 4 && pill.evaluate().isNotEmpty && tester.getRect(pill).top < 0; i++) {
    await tester.dragFrom(Offset(size.width / 2, size.height / 2), const Offset(0, 80));
    for (var f = 0; f < 20; f++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
  }
  if (pill.hitTestable().evaluate().isEmpty) {
    final strip = find.ancestor(
      of: pill,
      matching: find.byWidgetPredicate((w) => w is Scrollable && w.axisDirection == AxisDirection.right),
    );
    if (strip.evaluate().isNotEmpty) {
      final ahead = tester.getCenter(pill).dx > size.width;
      await tester.dragUntilVisible(pill, strip.first, Offset(ahead ? -80 : 80, 0));
      await tester.pump();
    }
  }
  await tester.tap(pill.hitTestable().first);
}
