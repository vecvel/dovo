// The Home under the phone tab shell (owner request 2026-11-22): the shell draws the one tab bar
// (the Home draws none of its own), tablets get no bar, and tapping Library again goes back to the
// Home's `Home` tab, as the Home's own bar did.

import 'package:dovo_features/dovo_features.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../library_test_utils.dart';
import '../../tooltip_finder.dart';
import 'home_shell_support.dart';

Widget _shell({required List<DovoRootTab> selected}) => DovoPhoneTabShell(
      tabs: const [DovoRootTab.library, DovoRootTab.edit, DovoRootTab.more],
      current: DovoRootTab.library,
      onSelect: selected.add,
      child: DovoHomeScreen(
        onOpenPlayer: () {},
        onOpenFolder: (_) {},
        onOpenPlaylist: (_) {},
        onOpenSettings: () {},
        onOpenEditor: () {},
      ),
    );

void main() {
  for (final filesHome in [false, true]) {
    testWidgets('the shell draws the only tab bar (Files Home $filesHome)', (tester) async {
      useFilesHome(filesHome);
      useSurface(tester, const TestSurface(Size(390, 844), 1.0, padding: EdgeInsets.only(top: 47, bottom: 34)));
      final env = await LibraryTestEnv.create();
      final selected = <DovoRootTab>[];
      await tester.pumpWidget(libraryTestApp(env, _shell(selected: selected)));
      await pumpFrames(tester);
      expect(find.byType(HomePhoneTabBar), findsOneWidget);
      final items = tester.widget<HomePhoneTabBar>(find.byType(HomePhoneTabBar)).items;
      expect([for (final item in items) item.label], ['Library', 'Editor', 'More']);
      expect([for (final item in items) item.selected], [true, false, false]);
      await tester.tap(find.byKey(const ValueKey('home-tabbar-more')));
      await tester.tap(find.byKey(const ValueKey('home-tabbar-editor')));
      expect(selected, [DovoRootTab.more, DovoRootTab.edit]);
      expect(tester.takeException(), isNull);
      await finishHome(tester, env);
    });
  }

  testWidgets('tablets get no tab bar under the shell', (tester) async {
    useSurface(tester, const TestSurface(Size(820, 1180), 1.0));
    final env = await LibraryTestEnv.create();
    await tester.pumpWidget(libraryTestApp(env, _shell(selected: [])));
    await pumpFrames(tester);
    expect(find.byType(HomePhoneTabBar), findsNothing);
    expect(find.tooltip('Settings'), findsOneWidget);
    await finishHome(tester, env);
  });

  testWidgets('tapping Library again shows the Home tab', (tester) async {
    useFilesHome(true);
    useSurface(tester, const TestSurface(Size(390, 844), 1.0, padding: EdgeInsets.only(top: 47, bottom: 34)));
    final env = await LibraryTestEnv.create();
    final selected = <DovoRootTab>[];
    await tester.pumpWidget(libraryTestApp(env, _shell(selected: selected)));
    await pumpFrames(tester);
    await tester.tap(find.byKey(homeTabKey(HomeTab.videos)));
    await pumpFrames(tester);
    expect(find.byKey(homeTabPageKey(HomeTab.videos)), findsOneWidget);
    expect(find.byKey(homeTabPageKey(HomeTab.home)), findsNothing);
    await tester.tap(find.byKey(const ValueKey('home-tabbar-library')));
    await pumpFrames(tester);
    expect(selected, [DovoRootTab.library]);
    expect(find.byKey(homeTabPageKey(HomeTab.home)), findsOneWidget);
    expect(find.byKey(homeTabPageKey(HomeTab.videos)), findsNothing);
    await finishHome(tester, env);
  });
}
