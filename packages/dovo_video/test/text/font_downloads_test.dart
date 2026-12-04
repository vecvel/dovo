// Font downloads in the UI (ENGINE_TODO §7.5): the picker shows a family that is not on the device
// with its download size, starts its download once its row is on screen, shows the progress on that
// row, and picks it once it is registered; offline it says so with Try again while Figtree still
// works. The editor banner reports the project's fonts while they download or when they cannot,
// with Try again. The store runs over a temp folder with a fake fetch (no network).

import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dovo_data/download.dart' show DownloadProgress, DownloadTarget;
import 'package:dovo_render/fonts.dart';
import 'package:dovo_render/plan.dart' show ProjectId;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:dovo_video/core/ops.dart' show SetSubtitleStyle;
import 'package:dovo_video/core/model.dart' show SubtitleStyle;
import 'package:dovo_video/src/app/strings/text_strings.dart';
import 'package:dovo_video/src/editor/panels/font_picker.dart';
import 'package:dovo_video/src/editor/text/content_font_store.dart';
import 'package:dovo_video/src/editor/text/font_catalog.dart';
import 'package:dovo_video/src/editor/text/font_download_banner.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import '../preview/rich_overlay/rich_overlay_support.dart' show cueProject;
import '../support/support.dart';

String _fixtureOf(String url) {
  for (final f in allContentFontFamilies) {
    for (final file in f.files) {
      if (file.url == url) return '../dovo_render/test_fixtures/fonts/catalog/${f.folder}/${f.dir}/${file.name}';
    }
  }
  throw StateError('no fixture for $url');
}

ContentFontFamily _family(String id) => allContentFontFamilies.firstWhere((f) => f.id == id);

/// A fetch that copies the byte-identical test copy in two halves and waits between them until the
/// family is let through ([release]); offline while [online] is false.
final class _Fetch {
  bool online = true;
  final Map<String, Completer<void>> _gates = {};
  final Set<String> started = {};

  Completer<void> _gate(String url) => _gates.putIfAbsent(url, Completer<void>.new);

  void release(String id) {
    for (final f in _family(id).files) {
      final g = _gate(f.url);
      if (!g.isCompleted) g.complete();
    }
  }

  Future<void> call(DownloadTarget target, DownloadProgress onProgress) async {
    if (!online) throw const SocketException('Failed host lookup');
    started.add(target.url);
    final bytes = File(_fixtureOf(target.url)).readAsBytesSync();
    final half = bytes.length ~/ 2;
    File(target.partPath).writeAsBytesSync(bytes.sublist(0, half));
    onProgress(half, force: true);
    await _gate(target.url).future;
    File(target.partPath).writeAsBytesSync(bytes.sublist(half), mode: FileMode.append);
    onProgress(bytes.length, force: true);
  }

  bool startedFamily(String id) => _family(id).files.any((f) => started.contains(f.url));
}

/// Waits in real time (the store does file I/O) until [done] holds, pumping between checks.
Future<void> _until(WidgetTester tester, bool Function() done) async {
  final deadline = DateTime.now().add(const Duration(seconds: 10));
  while (!done()) {
    if (DateTime.now().isAfter(deadline)) throw TimeoutException('condition not met');
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
    await tester.pump();
  }
}

String _caption(WidgetTester tester, String id) {
  final texts = tester.widgetList<Text>(find.descendant(of: find.byKey(FontPicker.rowKey(id)), matching: find.byType(Text)));
  return texts.map((t) => t.data).join(' | ');
}

void main() {
  late Directory dir;
  late _Fetch fetch;
  late List<String> registered;
  late ContentFontStore store;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('dovo_font_ui_');
    fetch = _Fetch();
    registered = [];
    store = ContentFontStore(
      directory: dir.path,
      fetch: fetch.call,
      register: (family, List<Uint8List> files) async => registered.add(family),
    );
  });
  tearDown(() {
    // Let every pending transfer finish so nothing writes into the deleted folder.
    for (final f in allContentFontFamilies) {
      fetch.release(f.id);
    }
    store.dispose();
    dir.deleteSync(recursive: true);
  });

  Future<List<String>> pumpPicker(WidgetTester tester, {String selected = 'figtree'}) async {
    final picks = <String>[];
    final harness = EditorTestHarness(overrides: [contentFontStoreProvider.overrideWithValue(store)]);
    await harness.pumpApp(
      tester,
      DefaultTextStyle(
        style: DovoTextStyles.body.copyWith(fontFamily: DovoFonts.family),
        child: ColoredBox(
          color: DovoColors.surfaceElevated,
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Consumer(
              builder: (context, ref, _) => FontPicker(
                catalog: FontCatalog(ready: ref.watch(contentFontReadyIdsProvider)),
                selectedId: selected,
                onSelected: picks.add,
              ),
            ),
          ),
        ),
      ),
      surface: const EditorSurface(Size(390, 1600)),
    );
    return picks;
  }

  testWidgets('a family not on the device shows its size, downloads when on screen, shows progress, then is picked', (tester) async {
    final picks = await pumpPicker(tester);
    // Before the visible rows ask for their families, the size of the download shows.
    final lora = _family('lora');
    expect(_caption(tester, 'lora'), contains(TextStrings.fontNotDownloaded(lora.downloadBytes)));
    expect(_caption(tester, 'figtree'), isNot(contains('Download')), reason: 'Figtree ships with the app');

    // The rows on screen start their downloads (three at a time); progress shows on the row.
    await _until(tester, () => fetch.startedFamily('inter'));
    final progress = find.byKey(FontPicker.progressKey('inter'));
    await _until(tester, () => progress.evaluate().isNotEmpty && (tester.widget<DovoProgressBar>(progress).value ?? 0) > 0);
    expect(tester.widget<DovoProgressBar>(progress).value, lessThan(1));
    expect(find.byKey(FontPicker.progressKey('figtree')), findsNothing);

    // Tapping a family that is still downloading picks it once it is registered, not before.
    await tester.tap(find.byKey(FontPicker.rowKey('inter')));
    await tester.pump();
    expect(picks, isEmpty);
    fetch.release('inter');
    await _until(tester, () => picks.isNotEmpty);
    expect(picks, ['inter']);
    expect(registered, contains(_family('inter').packagedFamily));
    expect(store.statusOf('inter'), ContentFontStatus.ready);
    await _until(tester, () => find.byKey(FontPicker.progressKey('inter')).evaluate().isEmpty);
    final name = find.descendant(of: find.byKey(FontPicker.rowKey('inter')), matching: find.text('Inter'));
    expect(tester.widget<Text>(name).style!.fontFamily, _family('inter').packagedFamily, reason: 'drawn in itself once ready');
    expect(find.byKey(FontPicker.offlineKey), findsNothing);
  });

  testWidgets('offline: a clear note with Try again; Figtree still picks at once', (tester) async {
    fetch.online = false;
    final picks = await pumpPicker(tester, selected: 'inter');
    await _until(tester, () => store.offline);
    await _until(tester, () => find.byKey(FontPicker.offlineKey).evaluate().isNotEmpty);
    expect(find.descendant(of: find.byKey(FontPicker.offlineKey), matching: find.text(TextStrings.fontsOffline)), findsOneWidget);
    // Queued families fail one after another, each row saying so.
    await _until(tester, () => _caption(tester, 'lora').contains(TextStrings.fontDownloadFailed));

    await tester.tap(find.byKey(FontPicker.rowKey('figtree')));
    await tester.pump();
    expect(picks, ['figtree'], reason: 'the bundled font works offline');

    // Back online, Try again downloads the failed families and the note goes away.
    fetch.online = true;
    for (final f in allContentFontFamilies) {
      fetch.release(f.id);
    }
    await tester.tap(find.descendant(of: find.byKey(FontPicker.offlineKey), matching: find.text(TextStrings.fontsTryAgain)));
    await tester.pump();
    await _until(tester, () => store.statusOf('lora').isReady);
    await _until(tester, () => find.byKey(FontPicker.offlineKey).evaluate().isEmpty);
    expect(registered, contains(_family('lora').packagedFamily));
  });

  group('the project banner', () {
    const id = ProjectId('pr_fontbanner01');

    Future<void> pumpBanner(WidgetTester tester) => EditorTestHarness(overrides: [
          contentFontStoreProvider.overrideWithValue(store),
          projectContentFontsProvider.overrideWith((ref, _) => {'lora'}),
        ]).pumpApp(tester, const Align(alignment: Alignment.topCenter, child: FontDownloadBanner(projectId: id)));

    testWidgets('downloading, then gone once the font is ready', (tester) async {
      await pumpBanner(tester);
      unawaited(store.ensureReady('lora'));
      await _until(tester, () => store.statusOf('lora').state == ContentFontState.downloading);
      await _until(tester, () => find.byKey(FontDownloadBanner.bannerKey).evaluate().isNotEmpty);
      expect(find.text(TextStrings.projectFontsDownloading(1)), findsOneWidget);
      expect(find.byKey(FontDownloadBanner.retryKey), findsNothing);
      fetch.release('lora');
      await _until(tester, () => store.statusOf('lora').isReady);
      await _until(tester, () => find.byKey(FontDownloadBanner.bannerKey).evaluate().isEmpty);
    });

    testWidgets('offline: says the text shows in Figtree and export waits; Try again downloads it', (tester) async {
      fetch.online = false;
      await pumpBanner(tester);
      await tester.runAsync(() => store.ensureReady('lora'));
      await _until(tester, () => find.byKey(FontDownloadBanner.retryKey).evaluate().isNotEmpty);
      expect(find.text(TextStrings.projectFontsMissing(1)), findsOneWidget);
      expect(find.text(TextStrings.projectFontsOfflineHint), findsOneWidget);

      fetch
        ..online = true
        ..release('lora');
      await tester.tap(find.byKey(FontDownloadBanner.retryKey));
      await tester.pump();
      await _until(tester, () => store.statusOf('lora').isReady);
      await _until(tester, () => find.byKey(FontDownloadBanner.bannerKey).evaluate().isEmpty);
    });
  });

  test('projectDownloadFontIds: the catalog fonts a project uses that do not ship', () {
    final (plain, _) = cueProject('Hello');
    expect(projectDownloadFontIds(plain), isEmpty, reason: 'Figtree ships');
    final (arabic, _) = cueProject('مرحبا', extra: (ids) => [SetSubtitleStyle(ids.track, const SubtitleStyle(fontFamily: 'noto-sans-arabic'))]);
    expect(projectDownloadFontIds(arabic), {'noto-sans-arabic'});
    expect(projectDownloadFontIds(null), isEmpty);
  });
}
