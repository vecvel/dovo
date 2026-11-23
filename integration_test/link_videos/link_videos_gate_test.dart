// TEMPORARY (LINK_VIDEOS.md Gate smoke on the iOS Simulator; deleted after the run).
//
// Boots the app as lib/main.dart does (hybrid engine, repositories, the Files Home wiring with the
// library, import and resume frames, the native dovo_downloads port), with two changes: the video
// editor stays unavailable (not under test), and the link-download port accepts plain http so the
// generated media served by `python3 -m http.server` on 127.0.0.1 can be saved (the real port
// offers https only, App Transport Security). The download itself is the real native one.
//
// Report lines carry counts, positions and flags only (rule 30).

// ignore_for_file: implementation_imports, avoid_print

import 'dart:async';
import 'dart:io';

import 'package:dovo/app.dart';
import 'package:dovo/wiring/files_home_wiring.dart' show filesHomeOverrides;
import 'package:dovo/wiring/link_save_wiring.dart' show NativeLinkDownloadPort, linkSaveStagingIn;
import 'package:dovo/wiring/player_wiring.dart' show createPlaybackEngine;
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_editor/dovo_editor.dart' show EditorBootstrap;
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/src/library/home/home_chrome.dart' show HomeImportButton;
import 'package:dovo_features/src/library/files/library_store_providers.dart' show libraryStoreProvider;
import 'package:dovo_features/src/player/link_save.dart';
import 'package:dovo_library/dovo_library.dart';
import 'package:dovo_platform/dovo_platform.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:integration_test/integration_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const String _base = String.fromEnvironment('DV_LNK_BASE');

void _say(String line) => print('DV_LNK_REPORT $line');

/// The real native port, with plain http allowed for the loopback server.
final class _LoopbackPort implements LinkDownloadPort {
  _LoopbackPort(this.inner);

  final NativeLinkDownloadPort inner;

  @override
  bool get allowsInsecureLinks => true;

  @override
  String get stagingDirectory => inner.stagingDirectory;

  @override
  Future<LinkHeadInfo> head(String url) => inner.head(url);

  @override
  Future<LinkNetworkInfo> network() => inner.network();

  @override
  Future<void> start({required String id, required String url, required String destinationPath}) =>
      inner.start(id: id, url: url, destinationPath: destinationPath);

  @override
  Future<void> cancel(String id) => inner.cancel(id);

  @override
  Future<List<String>> active() => inner.active();

  @override
  Stream<LinkSaveEvent> get events => inner.events;
}

Future<void> _tap(WidgetTester tester, Finder f) async {
  final g = await tester.startGesture(tester.getCenter(f.first));
  await tester.pump(const Duration(milliseconds: 100));
  await g.up();
  await tester.pump(const Duration(milliseconds: 50));
}

Future<void> _until(WidgetTester tester, String what, bool Function() ok, {Duration timeout = const Duration(seconds: 40)}) async {
  final end = DateTime.now().add(timeout);
  while (!ok()) {
    if (DateTime.now().isAfter(end)) throw TestFailure('timed out waiting for $what');
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<void> _frames(WidgetTester tester, Duration d) async {
  final end = DateTime.now().add(d);
  while (DateTime.now().isBefore(end)) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('link videos gate smoke', (tester) async {
    expect(_base, isNotEmpty, reason: 'pass --dart-define=DV_LNK_BASE');
    const mp4Url = '$_base/lnk_gate_clip.mp4';
    const mkvUrl = '$_base/lnk_gate_clip.mkv';

    // lib/main.dart, step by step.
    IncomingMediaBridge.setLaunchArgs(const []);
    await PlatformBridge.initializeWindow();
    if (PlatformBridge.isMobile) await PlayerOrientation.applyAppDefault();
    final prefs = await SharedPreferences.getInstance();
    final sessionRepo = SessionRepository(prefs);
    final libraryRepo = LibraryRepository(prefs);
    await sessionRepo.migrateMediaIds(libraryRepo.resolveStoredPath);
    final engine = createPlaybackEngine();
    await engine.initialize();
    final filesHome = await filesHomeOverrides(prefs: prefs);
    await AppStorage.initialize();
    final staging = linkSaveStagingIn(AppStorage.appDataDirectory.path);
    await Directory(staging).create(recursive: true);
    final port = _LoopbackPort(NativeLinkDownloadPort(stagingDirectory: staging));

    await tester.pumpWidget(ProviderScope(
      overrides: [
        playbackEngineProvider.overrideWithValue(engine),
        sessionRepositoryProvider.overrideWithValue(sessionRepo),
        libraryRepositoryProvider.overrideWithValue(libraryRepo),
        ...EditorBootstrap.unavailable(),
        ...filesHome.overrides,
        linkDownloadPortProvider.overrideWithValue(port),
      ],
      child: const DovoApp(),
    ));
    await _until(tester, 'Home', () => find.byType(DovoHomeScreen).evaluate().isNotEmpty);
    final container = ProviderScope.containerOf(tester.element(find.byType(DovoHomeScreen)));
    final frames = container.read(resumeFrameStoreProvider);
    final store = container.read(libraryStoreProvider);
    _say('wiring: frames ${frames != null}, library ${store != null}');
    expect(frames, isNotNull);
    expect(store, isNotNull);

    // A clean start for the two links (a leftover saved record from an earlier run would hide the option).
    for (final u in [mp4Url, mkvUrl]) {
      await libraryRepo.forgetSavedEntry(u);
    }

    PlayerState player() => container.read(playerControllerProvider);

    Future<void> openLinkViaDialog(String url) async {
      final button = find.byKey(const ValueKey('home-import'));
      _say('import buttons ${find.byType(HomeImportButton).evaluate().length}, keyed ${button.evaluate().length}, '
          'hittable ${button.hitTestable().evaluate().length}');
      await _tap(tester, button.hitTestable());
      await _frames(tester, const Duration(seconds: 1));
      _say('after tap: open file ${find.text('Open file').evaluate().length}, open link ${find.text('Open link').evaluate().length}');
      await _until(tester, 'import menu', () => find.text('Open link').evaluate().isNotEmpty, timeout: const Duration(seconds: 5));
      await _tap(tester, find.text('Open link'));
      await _until(tester, 'link dialog', () => find.byType(EditableText).evaluate().isNotEmpty, timeout: const Duration(seconds: 5));
      await tester.enterText(find.byType(EditableText).last, url);
      await tester.pump();
      await _tap(tester, find.text('Play'));
    }

    Future<Duration> playThenPause(String label, {required int seconds}) async {
      await _until(tester, '$label playing', () => player().status == PlaybackStatus.playing && player().position >= Duration(seconds: seconds),
          timeout: const Duration(seconds: 60));
      _say('$label plays: engine ${engine.runtimeType}, duration ${player().duration.inMilliseconds} ms');
      await container.read(playerControllerProvider.notifier).pause();
      await _until(tester, '$label paused', () => player().status == PlaybackStatus.paused);
      await _frames(tester, const Duration(seconds: 2));
      final at = container.read(playerControllerProvider.notifier).currentPosition;
      _say('$label paused at ${at.inMilliseconds} ms');
      return at;
    }

    Future<void> leavePlayer() async {
      final ctx = tester.element(find.byType(DovoPlayerScreen));
      GoRouter.of(ctx).pop();
      await _until(tester, 'player closed', () => find.byType(DovoPlayerScreen).evaluate().isEmpty);
      await _frames(tester, const Duration(seconds: 2));
    }

    Finder cardOf(String title) => find.ancestor(of: find.text(title), matching: find.byType(HomeMediaCard));

    // 1. The MP4 link: open it as a link, play, pause.
    await openLinkViaDialog(mp4Url);
    await _until(tester, 'player', () => find.byType(DovoPlayerScreen).evaluate().isNotEmpty);
    expect(player().currentMediaRef?.isRemote, isTrue);
    final pausedAt = await playThenPause('mp4 link', seconds: 6);
    await _until(tester, 'mp4 frame file', () => frames!.lookup(mp4Url) != null, timeout: const Duration(seconds: 10));
    final mp4Frame = File(frames!.lookup(mp4Url)!.path);
    _say('mp4 frame captured on pause: ${mp4Frame.lengthSync()} bytes');
    await leavePlayer();

    // The Continue watching card shows the frame.
    final mp4Title = MediaUrl.tryParse(mp4Url)!.title;
    await _until(tester, 'mp4 card', () => cardOf(mp4Title).evaluate().isNotEmpty);
    await _until(tester, 'mp4 card frame',
        () => find.descendant(of: cardOf(mp4Title), matching: find.byType(HomeResumeFrame)).evaluate().isNotEmpty,
        timeout: const Duration(seconds: 5));
    _say('check 1 pass: the mp4 link card shows its resume frame');
    final resumeBefore = sessionRepo.getResumeInfo(mp4Url);
    _say('resume point stored for the link: ${resumeBefore?.position.inMilliseconds} ms');

    // 2. ⋯ → Save to Dovo: the native download, then the import into Imported.
    await tester.ensureVisible(cardOf(mp4Title));
    await tester.pump();
    await _tap(tester, find.descendant(of: cardOf(mp4Title), matching: find.byType(DovoMenuIconTrigger)));
    await _until(tester, 'card menu', () => find.text('Save to Dovo').evaluate().isNotEmpty, timeout: const Duration(seconds: 5));
    await _tap(tester, find.text('Save to Dovo'));
    var sawProgress = false;
    final saveEnd = DateTime.now().add(const Duration(seconds: 90));
    while (libraryRepo.savedEntryIdFor(mp4Url) == null) {
      if (DateTime.now().isAfter(saveEnd)) throw TestFailure('timed out waiting for the save');
      if (find.textContaining('Saving…').evaluate().isNotEmpty) sawProgress = true;
      if (find.textContaining("Couldn't save").evaluate().isNotEmpty || find.textContaining('iOS saves only').evaluate().isNotEmpty) {
        throw TestFailure('the save failed (error toast)');
      }
      await tester.pump(const Duration(milliseconds: 50));
    }
    await _until(tester, 'save finished', () => container.read(linkSaveControllerProvider).isEmpty);
    await _until(tester, 'Saved toast', () => find.text('Saved to Dovo').evaluate().isNotEmpty, timeout: const Duration(seconds: 5));
    final entryId = EntryId.tryParse(libraryRepo.savedEntryIdFor(mp4Url)!)!;
    final entry = store!.reader.entry(entryId)!;
    final folder = store.reader.folder(entry.folderId);
    final savedPath = store.paths.entryFile(entry.id, entry.displayName);
    _say('saved: progress toast seen $sawProgress, folder role ${folder?.systemRole?.name}, '
        'size ${entry.sizeBytes} bytes, served ${File('$_servedDir/lnk_gate_clip.mp4').existsSync() ? File('$_servedDir/lnk_gate_clip.mp4').lengthSync() : -1} bytes, '
        'file exists ${File(savedPath).existsSync()}, source ${entry.sourceHint.name}');
    expect(folder?.systemRole, FolderSystemRole.imported);
    expect(File(savedPath).existsSync(), isTrue);
    expect(Directory(staging).listSync().whereType<File>().where((f) => f.path.contains('lnk_')), isEmpty,
        reason: 'the staged download is removed after the import');
    _say('check 2 pass: Save to Dovo downloaded the link into Imported');

    // Continue watching now points at the saved file, with the position and the frame.
    final history = libraryRepo.getRecentlyPlayed();
    final saved = history.firstWhere((m) => m.pathOrUri == savedPath);
    expect(history.any((m) => m.pathOrUri == mp4Url), isFalse);
    final resumeAfter = sessionRepo.getResumeInfo(saved.id);
    _say('repointed: link gone from history, saved copy listed, resume ${resumeAfter?.position.inMilliseconds} ms, '
        'frame moved ${frames.lookup(savedPath) != null}, link frame left ${frames.lookup(mp4Url) != null}');
    expect(resumeAfter, isNotNull);
    expect((resumeAfter!.position - pausedAt).abs(), lessThan(const Duration(seconds: 2)));
    expect(frames.lookup(savedPath), isNotNull);
    await _frames(tester, const Duration(seconds: 3));
    await _until(tester, 'saved card frame',
        () => find.descendant(of: cardOf(saved.title), matching: find.byType(HomeResumeFrame)).evaluate().isNotEmpty,
        timeout: const Duration(seconds: 5));

    // 3. The card plays the local file at the same position.
    await tester.ensureVisible(cardOf(saved.title));
    await tester.pump();
    await _tap(tester, find.descendant(of: cardOf(saved.title), matching: find.byType(HomeResumeFrame)));
    await _until(tester, 'player (saved copy)', () => find.byType(DovoPlayerScreen).evaluate().isNotEmpty);
    await _until(tester, 'saved copy playing',
        () => player().currentMediaRef?.pathOrUri == savedPath && player().status == PlaybackStatus.playing,
        timeout: const Duration(seconds: 30));
    final startedAt = player().position;
    _say('saved copy plays: local ${player().currentMediaRef?.isRemote == false}, started at ${startedAt.inMilliseconds} ms '
        '(paused at ${pausedAt.inMilliseconds} ms)');
    expect(player().currentMediaRef?.isRemote, isFalse);
    expect(startedAt, greaterThanOrEqualTo(pausedAt - const Duration(seconds: 2)));
    expect(startedAt, lessThan(pausedAt + const Duration(seconds: 4)));
    _say('check 3 pass: the card plays the local file at the same position');
    await container.read(playerControllerProvider.notifier).pause();
    await _frames(tester, const Duration(seconds: 1));
    await leavePlayer();

    // 4. An MKV link shows its frame too.
    await openLinkViaDialog(mkvUrl);
    await _until(tester, 'player (mkv)', () => find.byType(DovoPlayerScreen).evaluate().isNotEmpty);
    await playThenPause('mkv link', seconds: 4);
    await _until(tester, 'mkv frame file', () => frames.lookup(mkvUrl) != null, timeout: const Duration(seconds: 10));
    _say('mkv frame captured: ${File(frames.lookup(mkvUrl)!.path).lengthSync()} bytes');
    await leavePlayer();
    final mkvTitle = MediaUrl.tryParse(mkvUrl)!.title;
    await _until(tester, 'mkv card', () => cardOf(mkvTitle).evaluate().isNotEmpty);
    await _until(tester, 'mkv card frame',
        () => find.descendant(of: cardOf(mkvTitle), matching: find.byType(HomeResumeFrame)).evaluate().isNotEmpty,
        timeout: const Duration(seconds: 5));
    _say('check 4 pass: the mkv link card shows its resume frame');

    expect(tester.takeException(), isNull);
    _say('all checks passed');
    DovoToast.dismiss();
    await _frames(tester, const Duration(seconds: 1));
  });
}

const String _servedDir = String.fromEnvironment('DV_LNK_SERVED');
