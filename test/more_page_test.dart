// The phone's More page (owner request 2026-11-22): the tab bar's More opens it in place of
// Settings; it lists Tools, App and About, and each row opens its existing screen. Settings opened
// from it shows only settings (and opens at Privacy for the Privacy row); the Saved signatures
// row follows DANAVIEW_FILES_HOME and the platform's sign tool; tablets keep the top bar's gear
// opening the full Settings. No overflow at 280 and 375 px with text scale 1.35.

import 'package:danaview/app.dart';
import 'package:danaview/router/app_router.dart';
import 'package:danaview/wiring/more_wiring.dart';
import 'package:danaview/wiring/pdf_tools_wiring.dart' show pdfToolsSupportedProvider, signatureStoreProvider;
import 'package:danaview_documents/danaview_documents.dart' show SavedSignature, SignatureKind, SignatureStore;
import 'package:danaview_features/danaview_features.dart';
import 'package:danaview_features/licenses.dart' show DanaviewLicensesScreen;
import 'package:danaview_features/src/flags.dart';
import 'package:danaview_pdf/danaview_pdf.dart' show PdfTool;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import 'library_test_utils.dart';
import 'tooltip_finder.dart';

final class _Signatures extends SignatureStore {
  _Signatures(this.saved);

  final int saved;

  @override
  Future<List<SavedSignature>> list() async => [
        for (var i = 0; i < saved; i++)
          SavedSignature(
            id: 'sig-$i',
            path: '/support/signatures/sig-$i.png',
            kind: SignatureKind.drawn,
            createdAt: DateTime.utc(2026, 11, 1),
            width: 300,
            height: 100,
          ),
      ];

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnimplementedError();
}

const _sections = ['Tools', 'App', 'About'];

Finder _row(Key key) => find.byKey(key);

Future<LibraryTestEnv> _pumpApp(WidgetTester tester, {Size size = const Size(390, 844)}) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
  addTearDown(() => debugDefaultTargetPlatformOverride = null);
  useSurface(tester, TestSurface(size, 1.0, padding: const EdgeInsets.only(top: 47, bottom: 34)));
  final env = await LibraryTestEnv.create();
  await tester.pumpWidget(ProviderScope(overrides: env.overrides, child: const DanaviewApp()));
  await pumpFrames(tester);
  return env;
}

Future<void> _finish(WidgetTester tester, LibraryTestEnv env) async {
  DanaviewToast.dismiss();
  await tester.pumpWidget(const SizedBox());
  await pumpFrames(tester, count: 4);
  await env.dispose();
}

GoRouter _router(WidgetTester tester) => GoRouter.of(tester.element(find.byType(Navigator).first));

/// [screen] alone, with the overrides the Saved signatures row reads.
Widget _moreApp(LibraryTestEnv env, {double textScale = 1.0, int? signatures}) => libraryTestApp(
      env,
      AppMoreScreen(
        onNavigate: (_) {},
        onOpenSettings: () {},
        onOpenPrivacy: () {},
        onOpenSavedSignatures: () {},
        onOpenHelp: () {},
        onOpenLicences: () {},
        onBack: () {},
      ),
      textScale: textScale,
      overrides: [
        if (signatures != null) signatureStoreProvider.overrideWithValue(_Signatures(signatures)),
        pdfToolsSupportedProvider.overrideWith((ref) async => {PdfTool.sign}),
      ],
    );

void main() {
  testWidgets('the phone tab bar More opens the More page with Tools, App and About', (tester) async {
    final env = await _pumpApp(tester);
    final more = find.byKey(const ValueKey('home-tabbar-more'));
    expect(more, findsOneWidget);
    expect(find.descendant(of: more, matching: find.tooltip('Settings')), findsNothing);
    expect(find.bySemanticsLabel('More'), findsOneWidget);
    await tester.tap(more);
    await pumpFrames(tester);
    expect(find.byType(DanaviewMoreScreen), findsOneWidget);
    expect(find.byType(DanaviewSettingsScreen), findsNothing);
    expect(_router(tester).state.uri.toString(), moreLocation);
    expect(find.descendant(of: find.byType(DanaviewMoreScreen), matching: find.text(DanaviewMoreScreen.title)), findsOneWidget);
    for (final section in _sections) {
      expect(find.widgetWithText(DanaviewSectionHeader, section), findsOneWidget, reason: section);
    }
    expect(find.byType(DanaviewGroupedList), findsNWidgets(3));
    // Rows in their groups and order.
    List<String> titles(String group) => [
          for (final tile in tester.widgetList<DanaviewListTile>(
            find.descendant(of: find.byKey(ValueKey('more-group-$group')), matching: find.byType(DanaviewListTile)),
          ))
            tile.title,
        ];
    expect(titles('tools'), ['Speed test', 'Media info', 'Stream check', 'Storage']);
    // DANAVIEW_FILES_HOME off: no Saved signatures.
    expect(titles('app'), ['Settings', 'Privacy']);
    expect(titles('about'), ['Help and feedback', 'Licences', 'About Danaview']);
    expect(tester.widget<DanaviewListTile>(_row(MoreRowKeys.about)).value, danaviewAppVersion);
    // Neutral icon tiles and chevrons on every row.
    for (final tile in tester.widgetList<DanaviewListTile>(find.byType(DanaviewListTile))) {
      expect(tile.leading, isA<DanaviewIconTile>(), reason: tile.title);
      expect(tile.showChevron, isTrue, reason: tile.title);
    }
    expect(tester.takeException(), isNull);
    await _finish(tester, env);
  });

  final destinations = <(Key, String, Finder Function())>[
    (MoreRowKeys.speedTest, '/settings/speed-test', () => find.byType(DanaviewSpeedTestScreen)),
    (MoreRowKeys.mediaInfo, '/settings/media-info', () => find.byType(DanaviewMediaInfoScreen)),
    (MoreRowKeys.streamCheck, '/settings/stream-check', () => find.byType(DanaviewStreamCheckScreen)),
    (MoreRowKeys.storage, '/settings/storage', () => find.byType(DanaviewStorageScreen)),
    (MoreRowKeys.settings, '/settings?from=more', () => find.byType(DanaviewSettingsScreen)),
    (MoreRowKeys.privacy, '/settings?from=more&section=privacy', () => find.byType(DanaviewSettingsScreen)),
    (MoreRowKeys.help, '/settings/about', () => find.byType(DanaviewAboutScreen)),
    (MoreRowKeys.licences, '/settings/licenses', () => find.byType(DanaviewLicensesScreen)),
    (MoreRowKeys.about, '/settings/about', () => find.byType(DanaviewAboutScreen)),
  ];
  for (final (key, location, screen) in destinations) {
    testWidgets('the More row $key opens $location and Back returns to More', (tester) async {
      final env = await _pumpApp(tester);
      await tester.tap(find.byKey(const ValueKey('home-tabbar-more')));
      await pumpFrames(tester);
      await tester.ensureVisible(_row(key));
      await tester.pump();
      await tester.tap(_row(key));
      await pumpFrames(tester, count: 8);
      expect(screen(), findsOneWidget, reason: '$key');
      expect(_router(tester).state.uri.toString(), location);
      if (key == MoreRowKeys.settings || key == MoreRowKeys.privacy) {
        final settings = tester.widget<DanaviewSettingsScreen>(find.byType(DanaviewSettingsScreen));
        expect(settings.fromMorePage, isTrue);
        // Only settings: the More page's tools and about pages are left out.
        for (final title in ['Speed test', 'Stream check', 'Media info', 'Storage & history', 'About Danaview']) {
          expect(find.text(title), findsNothing, reason: title);
        }
        expect(find.text('Data usage'), findsOneWidget);
        if (key == MoreRowKeys.privacy) {
          expect(settings.initialSection, SettingsSectionSlot.privacy);
          // Settings › Privacy is scrolled to the top of the list (or as far as the list scrolls).
          final privacy = find.byKey(const ValueKey('settings-section-privacy'));
          final list = find.descendant(of: find.byType(DanaviewSettingsScreen), matching: find.byType(Scrollable)).first;
          final position = tester.state<ScrollableState>(list).position;
          final listTop = tester.getTopLeft(list).dy;
          final top = tester.getTopLeft(privacy).dy;
          expect(top, greaterThanOrEqualTo(listTop - 0.5));
          expect(position.pixels == position.maxScrollExtent || (top - listTop).abs() < 0.5, isTrue,
              reason: 'privacy at $top, list at $listTop, scrolled ${position.pixels} of ${position.maxScrollExtent}');
        }
      }
      _router(tester).pop();
      await pumpFrames(tester, count: 8);
      expect(find.byType(DanaviewMoreScreen), findsOneWidget, reason: '$key');
      expect(tester.takeException(), isNull);
      await _finish(tester, env);
    });
  }

  testWidgets('tablets keep the top bar gear opening the full Settings and have no More tab', (tester) async {
    final env = await _pumpApp(tester, size: const Size(820, 1180));
    expect(find.byKey(const ValueKey('home-tabbar-more')), findsNothing);
    await tester.tap(find.tooltip('Settings'));
    await pumpFrames(tester, count: 8);
    expect(_router(tester).state.uri.toString(), '/settings');
    final settings = tester.widget<DanaviewSettingsScreen>(find.byType(DanaviewSettingsScreen));
    expect(settings.fromMorePage, isFalse);
    expect(find.text('Speed test'), findsOneWidget);
    await _finish(tester, env);
  });

  group('Saved signatures row', () {
    tearDown(FeatureFlags.debugReset);

    testWidgets('shows the count with DANAVIEW_FILES_HOME on where the platform signs', (tester) async {
      FeatureFlags.debugFilesHomeOverride = true;
      useSurface(tester, const TestSurface(Size(390, 844), 1.0));
      final env = await LibraryTestEnv.create();
      await tester.pumpWidget(_moreApp(env, signatures: 3));
      await pumpFrames(tester);
      expect(_row(MoreRowKeys.savedSignatures), findsOneWidget);
      expect(tester.widget<DanaviewListTile>(_row(MoreRowKeys.savedSignatures)).value, '3');
      await _finish(tester, env);
    });

    testWidgets('is hidden with DANAVIEW_FILES_HOME off', (tester) async {
      FeatureFlags.debugFilesHomeOverride = false;
      useSurface(tester, const TestSurface(Size(390, 844), 1.0));
      final env = await LibraryTestEnv.create();
      await tester.pumpWidget(_moreApp(env, signatures: 3));
      await pumpFrames(tester);
      expect(_row(MoreRowKeys.savedSignatures), findsNothing);
      expect(_row(MoreRowKeys.privacy), findsOneWidget);
      await _finish(tester, env);
    });

    testWidgets('is hidden where signing is not wired', (tester) async {
      FeatureFlags.debugFilesHomeOverride = true;
      useSurface(tester, const TestSurface(Size(390, 844), 1.0));
      final env = await LibraryTestEnv.create();
      await tester.pumpWidget(_moreApp(env));
      await pumpFrames(tester);
      expect(_row(MoreRowKeys.savedSignatures), findsNothing);
      await _finish(tester, env);
    });
  });

  group('no overflow', () {
    tearDown(FeatureFlags.debugReset);
    for (final width in [280.0, 375.0]) {
      testWidgets('More page at ${width.toInt()} px, text scale 1.35', (tester) async {
        FeatureFlags.debugFilesHomeOverride = true;
        useSurface(tester, TestSurface(Size(width, 667), 1.35, padding: const EdgeInsets.only(top: 20)));
        final env = await LibraryTestEnv.create();
        await tester.pumpWidget(_moreApp(env, textScale: 1.35, signatures: 10));
        await pumpFrames(tester);
        expect(tester.takeException(), isNull);
        for (final tile in find.byType(DanaviewListTile).evaluate()) {
          final rect = tester.getRect(find.byWidget(tile.widget));
          expect(rect.left, greaterThanOrEqualTo(0));
          expect(rect.right, lessThanOrEqualTo(width));
        }
        // Gutters on both sides (no max width).
        final group = tester.getRect(find.byKey(const ValueKey('more-group-tools')));
        expect(group.left, DanaviewSpacing.pageGutter(width));
        expect(width - group.right, DanaviewSpacing.pageGutter(width));
        await _finish(tester, env);
      });
    }
  });
}
