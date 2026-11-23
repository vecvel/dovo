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
import 'package:dovo_features/src/library/photos/photos_tab_widgets.dart' show PhotoLibraryOptInRow;
import 'package:dovo_features/src/library/tabs/documents_tab.dart';
import 'package:dovo_features/src/library/tabs/photos_tab.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../library_test_utils.dart';
import '../filters/filters_support.dart';
import 'home_shell_support.dart';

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

/// The full-width line right under the tab strip: the theme's 0.5 pt divider, invisible at rest
/// and shown once a page scrolls under the strip (owner 2026-11-23).
void _expectSeparator(WidgetTester tester, Rect strip, String reason) {
  final box = find.ancestor(of: find.byKey(const ValueKey('home-files-top-bar')), matching: find.byType(DecoratedBox)).first;
  final side = ((tester.widget<DecoratedBox>(box).decoration as BoxDecoration).border! as Border).bottom;
  expect(side.color.a, 0, reason: '$reason: no line at rest');
  expect(homeTabStripSeparatorColor, DovoColors.divider, reason: reason);
  expect(side.width, homeTabStripSeparatorWidth, reason: reason);
  final rect = tester.getRect(box);
  final view = tester.view.physicalSize / tester.view.devicePixelRatio;
  expect(rect.left, 0, reason: reason);
  expect(rect.width, view.width, reason: reason);
  expect(rect.bottom, strip.bottom, reason: reason);
}

void main() {
  for (final surface in const [
    TestSurface(Size(402, 874), 1.0, padding: EdgeInsets.only(top: 47, bottom: 34)),
    TestSurface(Size(375, 667), 1.35, padding: EdgeInsets.only(top: 20)),
  ]) {
    testWidgets('every tab starts its first content homeTabTopInset below the strip at $surface', (tester) async {
      useFilesHome(true);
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
          onOpenPlaylist: (_) {},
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
      // The strip is the top bar's last row: the page starts at its bottom edge (the hairline).
      expect(tester.getTopLeft(find.byKey(homeTabPageKey(HomeTab.home))).dy, strip.bottom);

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
      // Just the videos grid (no section headers): its first card.
      final videosPage = find.byKey(homeTabPageKey(HomeTab.videos));
      expect(find.descendant(of: videosPage, matching: find.text('All videos')), findsNothing);
      final firstVideo = find.descendant(
        of: videosPage,
        matching: find.byWidgetPredicate(
            (w) => w.key is ValueKey<String> && (w.key! as ValueKey<String>).value.startsWith('library-video-')),
      );
      expect(firstVideo, findsWidgets);
      offsets[HomeTab.videos] = tester.getTopLeft(firstVideo.first).dy - strip.bottom;
      // The line stays the same once the page scrolls under it.
      await tester.drag(find.byKey(homeTabPageKey(HomeTab.videos)), const Offset(0, -80));
      await pumpFrames(tester);
      _expectSeparator(tester, strip, 'videos scrolled');
      await tester.drag(find.byKey(homeTabPageKey(HomeTab.videos)), const Offset(0, 200));
      await pumpFrames(tester);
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
}
