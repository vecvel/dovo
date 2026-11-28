// The four Home tabs start their first content the same distance below the tab strip (owner
// request 2026-11-22): exactly homeTabTopInset (DovoSpacing.page, 16 pt) below the strip's bottom edge
// and hairline on Home (the Folders section), Videos (the first video card), Photos (the opt-in row or the first date header) and
// Documents (the first rows); the Folders "See all" screen keeps the same distance below its top
// bar.

// The root package reaches dovo_library through dovo_features.
// ignore_for_file: depend_on_referenced_packages

import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/src/library/files/library_store_providers.dart';
import 'package:dovo_features/src/library/filters/entry_widgets.dart' show LibraryEntryRow;
import 'package:dovo_features/src/library/home/home_tab_host.dart' show homeTabTopInset;
import 'package:dovo_features/src/library/library_widgets.dart' show DovoLibraryFrame;
import 'package:dovo_features/src/library/photos/photos_tab_widgets.dart' show PhotoLibraryOptInRow;
import 'package:dovo_features/src/library/tabs/documents_tab.dart';
import 'package:dovo_features/src/library/tabs/photos_tab.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../library_test_utils.dart';
import '../filters/filters_support.dart';

/// The top of a section title's capitals: the visible start of a Home or Videos section, which
/// lines up with the top edge of the other tabs' first card (owner 2026-11-22).
double _headerContentTop(WidgetTester tester, String title) {
  final finder = find.descendant(
    of: find.byWidgetPredicate((w) => w is DovoSectionHeader && w.title == title),
    matching: find.text(title),
  );
  expect(finder, findsOneWidget, reason: title);
  final paragraph = tester.renderObject<RenderParagraph>(finder);
  final baseline = paragraph.computeDistanceToActualBaseline(TextBaseline.alphabetic);
  final fontSize = paragraph.textScaler.scale(paragraph.text.style!.fontSize!);
  return tester.getTopLeft(finder).dy + baseline - fontSize * 0.7;
}

/// The full-width line right under the tab strip: the bottom bar's 0.5 pt hairline, invisible at
/// rest and shown once a page scrolls under the strip (owner 2026-11-23).
void _expectSeparator(WidgetTester tester, Rect strip, String reason) {
  final box = find.ancestor(of: find.byKey(const ValueKey('home-files-top-bar')), matching: find.byType(DecoratedBox)).first;
  final side = ((tester.widget<DecoratedBox>(box).decoration as BoxDecoration).border! as Border).bottom;
  expect(side.color.a, 0, reason: '$reason: no line at rest');
  expect(homeTabStripSeparatorColor, DovoColors.barSeparator, reason: 'the shared bar line');
  expect(side.width, homeTabStripSeparatorWidth, reason: reason);
  final rect = tester.getRect(box);
  final view = tester.view.physicalSize / tester.view.devicePixelRatio;
  expect(rect.left, 0, reason: reason);
  expect(rect.width, view.width, reason: reason);
  expect(rect.bottom, strip.bottom, reason: reason);
}

/// Screen title bars draw no line under them, even once a page scrolls (owner 2026-11-25); the
/// edge keeps its space, transparent.
void _expectSeparatorShown(WidgetTester tester, String reason) {
  final box = find.ancestor(of: find.byKey(const ValueKey('home-files-top-bar')), matching: find.byType(DecoratedBox)).first;
  final side = ((tester.widget<DecoratedBox>(box).decoration as BoxDecoration).border! as Border).bottom;
  expect(side.color.a, 0, reason: reason);
}

void main() {
  for (final surface in const [
    TestSurface(Size(402, 874), 1.0, padding: EdgeInsets.only(top: 47, bottom: 34)),
    TestSurface(Size(375, 667), 1.35, padding: EdgeInsets.only(top: 20)),
  ]) {
    testWidgets('every tab starts its first content homeTabTopInset below the strip at $surface', (tester) async {
      useSurface(tester, surface);
      final env = await LibraryTestEnv.create();
      await env.library.addFolder('/Volumes/Media/Movies');
      final lib = await FixtureLibrary.open(tester);
      await lib.seedFixture(tester);
      await tester.pumpWidget(libraryTestApp(
        env,
        DovoHomeScreen(
          onOpenPlayer: () {},
          onOpenFolder: (_) {},
          onOpenVideoPlaylist: (_) {},
          onOpenSettings: () {},
          tabSlots: HomeTabSlots(
            photos: (_) => const PhotosTab(),
            documents: (_) => const DocumentsTab(),
            showDocuments: true,
          ),
        ),
        textScale: surface.textScale,
        overrides: [libraryStoreProvider.overrideWithValue(lib.store)],
      ));
      await pumpFrames(tester);
      expect(tester.takeException(), isNull);

      final strip = tester.getRect(find.byKey(const ValueKey('home-tab-strip')));
      // The strip is the top bar's last row. The header overlays the pages, which run up to the
      // screen's top with the header's height (down to the strip's bottom edge) as their inset.
      final homePage = find.byKey(homeTabPageKey(HomeTab.home));
      expect(tester.getTopLeft(homePage).dy, 0);
      expect(MediaQuery.paddingOf(tester.element(homePage)).top, strip.bottom);

      final offsets = <HomeTab, double>{};
      Future<void> show(HomeTab tab) async {
        await tester.ensureVisible(find.byKey(homeTabKey(tab)));
        await tester.pump();
        await tester.tap(find.byKey(homeTabKey(tab)));
        await pumpFrames(tester);
        expect(tester.takeException(), isNull);
        _expectSeparator(tester, strip, '$tab');
      }

      _expectSeparator(tester, strip, 'home');

      offsets[HomeTab.home] = _headerContentTop(tester, 'Folders') - strip.bottom;
      await show(HomeTab.videos);
      // No section headers: the video playlist rows (at least New video playlist) come first, then the videos.
      final videosPage = find.byKey(homeTabPageKey(HomeTab.videos));
      expect(find.descendant(of: videosPage, matching: find.text('All videos')), findsNothing);
      final videoPlaylists = find.descendant(of: videosPage, matching: find.byKey(const ValueKey('videos-video-playlists')));
      final firstVideo = find.descendant(
        of: videosPage,
        matching: find.byWidgetPredicate(
            (w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('library-video-')),
      );
      expect(firstVideo, findsWidgets);
      // The videos follow the video playlists after the gap between two Home sections.
      expect(tester.getTopLeft(firstVideo.first).dy - tester.getBottomLeft(videoPlaylists).dy, closeTo(DovoSpacing.section, 0.01));
      offsets[HomeTab.videos] = tester.getTopLeft(videoPlaylists).dy - strip.bottom;
      // (Scrolling shows the line: see 'the line under the tabs shows once a page scrolls' below; the
      // fixture's Videos page is too short to scroll.)
      await show(HomeTab.photos);
      // The Photos grid's first content: the "Show my photo library" row where the system library
      // exists, else the first date header.
      final optIn = find.byType(PhotoLibraryOptInRow);
      final firstHeader = find.byWidgetPredicate(
          (w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('photos-header-'));
      offsets[HomeTab.photos] =
          tester.getTopLeft(optIn.evaluate().isNotEmpty ? optIn : firstHeader.first).dy - strip.bottom;
      await show(HomeTab.documents);
      // The Documents rows start right under the page inset (the type chips moved into the sheet).
      offsets[HomeTab.documents] =
          tester.getTopLeft(find.byType(LibraryEntryRow).first).dy - strip.bottom;

      for (final MapEntry(key: tab, value: offset) in offsets.entries) {
        expect(offset, closeTo(homeTabTopInset, 0.01), reason: '$tab: $offsets');
      }
      expect(homeTabTopInset, DovoSpacing.page, reason: "16 pt under the strip, the side margin (owner 2026-11-23)");

      // The Folders "See all" screen: the same distance below its top bar.
      await show(HomeTab.home);
      await tester.tap(find.byKey(const ValueKey('home-folders-see-all')));
      await pumpFrames(tester, count: 8);
      final bar = tester.getRect(find.byKey(const ValueKey('home-screen-top-bar-folders')));
      final barBottom = bar.bottom.ceilToDouble();
      expect(_headerContentTop(tester, 'Folders') - barBottom, closeTo(homeTabTopInset, 0.01));

      await lib.close(tester);
      await env.dispose();
    });
  }

  testWidgets('the line under the tabs shows once a page scrolls', (tester) async {
    useSurface(tester, const TestSurface(Size(402, 874), 1.0));
    // The Home's nesting: the frame, then the tab host's IndexedStack, then a tab's scroll view.
    await tester.pumpWidget(Directionality(
      textDirection: TextDirection.ltr,
      child: MediaQuery(
        data: const MediaQueryData(size: Size(402, 874)),
        child: DovoLibraryFrame(
          separatorAtRest: false,
          scrolledSeparatorColor: homeTabStripSeparatorColor,
          separatorWidth: homeTabStripSeparatorWidth,
          scrollDepth: 2,
          topBar: const SizedBox(key: ValueKey('home-files-top-bar'), height: 44),
          body: IndexedStack(children: [
            ListView(key: const ValueKey('page'), children: [for (var i = 0; i < 60; i++) SizedBox(height: 40, child: Text('$i'))]),
          ]),
        ),
      ),
    ));
    Color edge() {
      final box = find.ancestor(of: find.byKey(const ValueKey('home-files-top-bar')), matching: find.byType(DecoratedBox)).first;
      return ((tester.widget<DecoratedBox>(box).decoration as BoxDecoration).border! as Border).bottom.color;
    }

    expect(edge().a, 0, reason: 'nothing at rest');
    await tester.drag(find.byKey(const ValueKey('page')), const Offset(0, -120));
    await tester.pump();
    _expectSeparatorShown(tester, 'scrolled');
    expect(edge().a, 0, reason: 'no line once scrolled either');
    await tester.drag(find.byKey(const ValueKey('page')), const Offset(0, 400));
    await tester.pumpAndSettle();
    expect(edge().a, 0, reason: 'back at the top');
  });

  testWidgets('on the real Home, scrolling a tab shows the line under the strip', (tester) async {
    useSurface(tester, const TestSurface(Size(402, 874), 1.0));
    final env = await LibraryTestEnv.create();
    final lib = await FixtureLibrary.open(tester);
    await tester.pumpWidget(libraryTestApp(
      env,
      DovoHomeScreen(
        onOpenPlayer: () {},
        onOpenFolder: (_) {},
        onOpenVideoPlaylist: (_) {},
        onOpenSettings: () {},
        tabSlots: HomeTabSlots(
          videos: (_) => ListView(
            key: const ValueKey('long-videos'),
            children: [for (var i = 0; i < 80; i++) SizedBox(height: 40, child: Text('row $i'))],
          ),
        ),
      ),
      overrides: [libraryStoreProvider.overrideWithValue(lib.store)],
    ));
    await pumpFrames(tester);
    await tester.tap(find.byKey(homeTabKey(HomeTab.videos)));
    await pumpFrames(tester);
    await tester.drag(find.byKey(const ValueKey('long-videos')), const Offset(0, -200));
    await pumpFrames(tester);
    _expectSeparatorShown(tester, 'real Home, Videos scrolled');
    await lib.close(tester);
    await env.dispose();
  });
}
