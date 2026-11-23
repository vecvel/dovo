// The phone's tab roots and More page (owner requests 2026-11-22): the tab bar's Library, Edit and
// More are real tabs. Switching shows each root in place with the tab bar still visible and keeps
// each tab's state; the roots have a large title and no back button. Screens opened from More are
// pushed with a back button that returns to More. More lists Profile, Tools, App and About (no
// Privacy or Saved signatures rows: Settings has them). Settings opened from More shows only
// settings (Data usage is a tool on More, Settings' editor section reads "Editor settings");
// tablets keep the top bar's gear opening the full Settings, whose sections read "Tools",
// "Editor settings" and "Privacy settings". No overflow at 280 and 375 px with text scale 1.35.

import 'package:dovo/app.dart';
import 'package:dovo/router/app_router.dart';
import 'package:dovo_data/dovo_data.dart' show ProfileRepository;
import 'package:dovo_domain/dovo_domain.dart' show UserProfile;
import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/licenses.dart' show DovoLicensesScreen;
import 'package:dovo_features/src/flags.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import 'library_test_utils.dart';
import 'tooltip_finder.dart';

const _sections = ['Tools', 'App', 'About'];

Finder _row(Key key) => find.byKey(key);

final _tabBar = find.byType(HomePhoneTabBar);
final _moreTab = find.byKey(const ValueKey('home-tabbar-more'));
final _libraryTab = find.byKey(const ValueKey('home-tabbar-library'));
final _back = find.tooltip('Back');

Future<LibraryTestEnv> _pumpApp(
  WidgetTester tester, {
  Size size = const Size(390, 844),
  Future<void> Function(LibraryTestEnv env)? before,
}) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
  useSurface(tester, TestSurface(size, 1.0, padding: const EdgeInsets.only(top: 47, bottom: 34)));
  final env = await LibraryTestEnv.create();
  await before?.call(env);
  await tester.pumpWidget(ProviderScope(overrides: env.overrides, child: const DovoApp()));
  await pumpFrames(tester);
  return env;
}

Future<void> _finish(WidgetTester tester, LibraryTestEnv env) async {
  DovoToast.dismiss();
  await tester.pumpWidget(const SizedBox());
  await pumpFrames(tester, count: 4);
  await env.dispose();
}

GoRouter _router(WidgetTester tester) => GoRouter.of(tester.element(find.byType(Navigator).first));

Future<void> _openMore(WidgetTester tester) async {
  await tester.tap(_moreTab);
  await pumpFrames(tester);
}

/// The tab bar is on screen with [selected] highlighted.
void _expectTabBar(WidgetTester tester, String selected) {
  expect(_tabBar, findsOneWidget);
  final bar = tester.getRect(_tabBar);
  final view = tester.view.physicalSize / tester.view.devicePixelRatio;
  expect(bar.bottom, view.height);
  final items = tester.widget<HomePhoneTabBar>(_tabBar).items;
  expect([for (final item in items) if (item.selected) item.label], [selected]);
}

/// [screen] alone.
Widget _moreApp(LibraryTestEnv env, {double textScale = 1.0}) => libraryTestApp(
      env,
      DovoMoreScreen(
        onNavigate: (_) {},
        onOpenSettings: () {},
        onOpenHelp: () {},
        onOpenLicences: () {},
      ),
      textScale: textScale,
    );

void main() {
  testWidgets('the tab bar More shows the More root in place: Profile, Tools, App and About, no back button',
      (tester) async {
    final env = await _pumpApp(tester);
    expect(_moreTab, findsOneWidget);
    expect(find.descendant(of: _moreTab, matching: find.tooltip('Settings')), findsNothing);
    expect(find.bySemanticsLabel('More'), findsOneWidget);
    // Library: the Home root, with the tab bar and no back button.
    _expectTabBar(tester, 'Library');
    expect(_back, findsNothing);
    // Every bar line (under the tabs, the title bars) runs edge to edge in the real app.
    void expectEdgeToEdge(String where) {
      final view = tester.view.physicalSize / tester.view.devicePixelRatio;
      for (final e in find.byType(DovoBarEdge).evaluate()) {
        final rect = tester.getRect(find.byWidget(e.widget));
        if (rect.width == 0) continue;
        expect(rect.left, 0, reason: '$where: left edge');
        expect(rect.right, view.width, reason: '$where: right edge');
      }
      expect(find.byType(DovoBarEdge), findsWidgets, reason: where);
    }

    expectEdgeToEdge('Library');
    await _openMore(tester);
    expect(find.byType(DovoMoreScreen), findsOneWidget);
    expectEdgeToEdge('More');
    expect(find.byType(DovoSettingsScreen), findsNothing);
    expect(_router(tester).state.uri.toString(), moreLocation);
    // A tab root: the tab bar stays, More is selected, no back button; the logo and a large
    // "Dovo" title like Library, with "More" as the header's spoken name.
    _expectTabBar(tester, 'More');
    expect(_back, findsNothing);
    final titleBar = find.byKey(const ValueKey('more-title-bar'));
    expect(find.descendant(of: titleBar, matching: find.byKey(const ValueKey('root-title-logo'))), findsOneWidget);
    expect(find.descendant(of: titleBar, matching: find.text('More')), findsNothing);
    final title = find.descendant(of: titleBar, matching: find.text('Dovo'));
    expect(title, findsOneWidget);
    expect(tester.widget<Text>(title).style, DovoTextStyles.largeTitle);
    expect(tester.getSemantics(title), isSemantics(isHeader: true));
    expect(tester.getSemantics(title).label, startsWith('More'));
    for (final section in _sections) {
      expect(find.widgetWithText(DovoSectionHeader, section), findsOneWidget, reason: section);
    }
    // Profile is the profile card (owner 2026-11-22); Tools, App and About are grouped lists.
    expect(find.byKey(MoreRowKeys.profile), findsOneWidget);
    expect(find.byType(DovoGroupedList), findsNWidgets(3));
    // Rows in their groups and order; Profile is the first group.
    List<String> titles(String group) => [
          for (final tile in tester.widgetList<DovoListTile>(
            find.descendant(of: find.byKey(ValueKey('more-group-$group')), matching: find.byType(DovoListTile)),
          ))
            tile.title,
        ];
    final groups = [
      for (final group in ['profile', 'tools', 'app', 'about']) tester.getRect(find.byKey(ValueKey('more-group-$group'))).top,
    ];
    expect([...groups]..sort(), groups);
    expect(find.descendant(of: _row(MoreRowKeys.profile), matching: find.text('Set up your profile')), findsOneWidget);
    expect(titles('tools'), ['Speed test', 'Stream check', 'Data usage', 'Media info', 'Storage']);
    expect(titles('app'), ['Settings']);
    // No Help row: it only opened About (owner 2026-11-23).
    expect(titles('about'), ['Licences', 'About Dovo']);
    // Privacy and Saved signatures moved to Settings.
    expect(find.text('Privacy'), findsNothing);
    expect(find.text('Saved signatures'), findsNothing);
    expect(tester.widget<DovoListTile>(_row(MoreRowKeys.about)).value, dovoAppVersion);
    // Chevrons on every row; neutral icon tiles on every row but Profile's avatar.
    for (final tile in tester.widgetList<DovoListTile>(find.byType(DovoListTile))) {
      expect(tile.leading, tile.key == MoreRowKeys.profile ? isNot(isA<DovoIconTile>()) : isA<DovoIconTile>(), reason: tile.title);
      expect(tile.showChevron, isTrue, reason: tile.title);
    }
    expect(tester.takeException(), isNull);
    await _finish(tester, env);
  });

  testWidgets('the More page shows "Set up your profile" until a profile is saved', (tester) async {
    final env = await _pumpApp(tester);
    await _openMore(tester);
    expect(find.descendant(of: _row(MoreRowKeys.profile), matching: find.text('Set up your profile')), findsOneWidget);
    await _finish(tester, env);
  });

  testWidgets('the Profile row shows the saved profile', (tester) async {
    final env = await _pumpApp(
      tester,
      before: (env) => ProfileRepository(env.prefs).save(const UserProfile(name: 'Ada Lovelace', email: 'ada@example.com')),
    );
    await _openMore(tester);
    expect(find.descendant(of: _row(MoreRowKeys.profile), matching: find.text('Ada Lovelace')), findsOneWidget);
    expect(find.descendant(of: _row(MoreRowKeys.profile), matching: find.text('ada@example.com')), findsOneWidget);
    expect(find.descendant(of: _row(MoreRowKeys.profile), matching: find.text('AL')), findsOneWidget);
    await _finish(tester, env);
  });

  testWidgets('switching tabs keeps each tab and its scroll position', (tester) async {
    final env = await _pumpApp(tester, size: const Size(320, 480));
    await _openMore(tester);
    final list = find.descendant(of: find.byType(DovoMoreScreen), matching: find.byType(Scrollable)).first;
    final more = tester.state<ScrollableState>(list);
    await tester.drag(list, const Offset(0, -120));
    await pumpFrames(tester);
    final offset = more.position.pixels;
    expect(offset, greaterThan(0));
    final home = tester.state(find.byType(DovoHomeScreen, skipOffstage: false));

    await tester.tap(_libraryTab);
    await pumpFrames(tester);
    expect(_router(tester).state.uri.toString(), '/');
    _expectTabBar(tester, 'Library');
    // The Home is the same page it was, not a new one.
    expect(tester.state(find.byType(DovoHomeScreen, skipOffstage: false)), same(home));

    await _openMore(tester);
    expect(tester.state<ScrollableState>(list), same(more));
    expect(more.position.pixels, offset);
    // Tapping More again keeps the More root.
    await _openMore(tester);
    expect(find.byType(DovoMoreScreen), findsOneWidget);
    _expectTabBar(tester, 'More');
    expect(tester.takeException(), isNull);
    await _finish(tester, env);
  });

  final destinations = <(Key, String, Finder Function())>[
    (MoreRowKeys.profile, '/settings/profile', () => find.byType(DovoProfileScreen)),
    (MoreRowKeys.speedTest, '/settings/speed-test', () => find.byType(DovoSpeedTestScreen)),
    (MoreRowKeys.mediaInfo, '/settings/media-info', () => find.byType(DovoMediaInfoScreen)),
    (MoreRowKeys.streamCheck, '/settings/stream-check', () => find.byType(DovoStreamCheckScreen)),
    (MoreRowKeys.dataUsage, '/settings/data-usage', () => find.byType(DovoDataUsageScreen)),
    (MoreRowKeys.storage, '/settings/storage', () => find.byType(DovoStorageScreen)),
    (MoreRowKeys.settings, '/settings?from=more', () => find.byType(DovoSettingsScreen)),
    (MoreRowKeys.licences, '/settings/licenses', () => find.byType(DovoLicensesScreen)),
    (MoreRowKeys.about, '/settings/about', () => find.byType(DovoAboutScreen)),
  ];
  for (final (key, location, screen) in destinations) {
    testWidgets('the More row $key opens $location with a back button that returns to More', (tester) async {
      final env = await _pumpApp(tester);
      await _openMore(tester);
      await tester.ensureVisible(_row(key));
      await tester.pump();
      await tester.tap(_row(key));
      await pumpFrames(tester, count: 8);
      expect(screen(), findsOneWidget, reason: '$key');
      expect(_router(tester).state.uri.toString(), location);
      // Pushed above the tab shell: it covers the tab bar.
      expect(_tabBar.hitTestable(), findsNothing);
      if (key == MoreRowKeys.settings) {
        final settings = tester.widget<DovoSettingsScreen>(find.byType(DovoSettingsScreen));
        expect(settings.fromMorePage, isTrue);
        // Only settings: the More page's tools and about pages are left out.
        for (final title in ['Speed test', 'Stream check', 'Data usage', 'Media info', 'Storage & history', 'About Dovo']) {
          expect(find.text(title), findsNothing, reason: title);
        }
        expect(find.text('Tools'), findsNothing);
        expect(find.text('Tools settings'), findsNothing);
        // The editors' settings section shows when the app has an editor.
        expect(find.text('Editor settings'), settings.onOpenEditorSettings == null ? findsNothing : findsOneWidget);
      }
      final back = find.descendant(of: screen(), matching: _back);
      expect(back, findsOneWidget, reason: '$key');
      await tester.tap(back);
      await pumpFrames(tester, count: 8);
      expect(find.byType(DovoMoreScreen), findsOneWidget, reason: '$key');
      expect(_router(tester).state.uri.toString(), moreLocation);
      _expectTabBar(tester, 'More');
      expect(tester.takeException(), isNull);
      await _finish(tester, env);
    });
  }

  testWidgets('tablets keep the top bar gear opening the full Settings and have no tab bar', (tester) async {
    final env = await _pumpApp(tester, size: const Size(820, 1180));
    expect(_moreTab, findsNothing);
    expect(_tabBar, findsNothing);
    await tester.tap(find.tooltip('Settings'));
    await pumpFrames(tester, count: 8);
    expect(_router(tester).state.uri.toString(), '/settings');
    final settings = tester.widget<DovoSettingsScreen>(find.byType(DovoSettingsScreen));
    expect(settings.fromMorePage, isFalse);
    expect(find.text('Speed test'), findsOneWidget);
    // The section labels.
    expect(find.text('Tools'), findsOneWidget);
    expect(find.text('Data usage'), findsOneWidget);
    expect(find.text('Editor settings'), settings.onOpenEditorSettings == null ? findsNothing : findsOneWidget);
    expect(find.text('Tools settings'), findsNothing);
    await tester.scrollUntilVisible(find.text('Privacy settings'), 200);
    expect(find.text('Privacy settings'), findsOneWidget);
    expect(find.text('Privacy'), findsNothing);
    await _finish(tester, env);
  });

  testWidgets('the More root shown without a tab bar has a back button to the Home', (tester) async {
    final env = await _pumpApp(tester, size: const Size(820, 1180));
    _router(tester).go(moreLocation);
    await pumpFrames(tester);
    expect(find.byType(DovoMoreScreen), findsOneWidget);
    expect(_tabBar, findsNothing);
    await tester.tap(_back);
    await pumpFrames(tester);
    expect(_router(tester).state.uri.toString(), '/');
    await _finish(tester, env);
  });

  group('no overflow', () {
    tearDown(FeatureFlags.debugReset);
    for (final width in [280.0, 375.0]) {
      testWidgets('More page at ${width.toInt()} px, text scale 1.35', (tester) async {
        FeatureFlags.debugFilesHomeOverride = true;
        useSurface(tester, TestSurface(Size(width, 667), 1.35, padding: const EdgeInsets.only(top: 20)));
        final env = await LibraryTestEnv.create();
        await tester.pumpWidget(_moreApp(env, textScale: 1.35));
        await pumpFrames(tester);
        expect(tester.takeException(), isNull);
        for (final tile in find.byType(DovoListTile).evaluate()) {
          final rect = tester.getRect(find.byWidget(tile.widget));
          expect(rect.left, greaterThanOrEqualTo(0));
          expect(rect.right, lessThanOrEqualTo(width));
        }
        // Gutters on both sides (no max width).
        final group = tester.getRect(find.byKey(const ValueKey('more-group-tools')));
        expect(group.left, DovoSpacing.pageGutter(width));
        expect(width - group.right, DovoSpacing.pageGutter(width));
        await _finish(tester, env);
      });
    }
  });
}
