// The Editor hub's project cards match the editor's Projects screen cards on an iPhone (402 pt):
// the same card size (a Projects grid column, not a wide media card), the same 16:9 poster area,
// and the name and "1:24 · 9:16 · Edited …" line in the same places and styles.

// The Projects screen card lives under danaview_editor's lib/src/.
// ignore_for_file: implementation_imports

import 'package:danaview/edit_hub/edit_hub_screen.dart';
import 'package:danaview_editor/src/projects/project_card.dart';
import 'package:danaview_editor/danaview_editor.dart' show ProjectId, ProjectSummary, projectsInsets;
import 'package:danaview_editor_core/model.dart' as core show AspectRatio;
import 'package:danaview_features/danaview_features.dart'
    show HomeProject, HomeProjectCard, homeProjectCardWidth, homeProjectsClockProvider, homeProjectsProvider;
import 'package:danaview_ui_kit/danaview_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

final DateTime _now = DateTime(2026, 11, 22, 12);
final DateTime _edited = _now.subtract(const Duration(hours: 2));

const double _phoneWidth = 402;

ProjectSummary _summary(String id, String name) => ProjectSummary(
      id: ProjectId(id),
      name: name,
      updatedAt: _edited,
      duration: 84 * 1000000,
      aspect: core.AspectRatio.portrait9x16,
    );

HomeProject _project(String id, String name) =>
    HomeProject(id: id, name: name, updatedAt: _edited, details: '1:24 · 9:16', aspectRatio: 9 / 16);

Widget _app(Widget home, {List<Override> overrides = const []}) => ProviderScope(
      key: UniqueKey(),
      overrides: overrides,
      child: MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: DanaviewTheme.darkTheme.copyWith(platform: TargetPlatform.iOS),
        home: home,
      ),
    );

/// The Projects screen card's menu (it adds the More button beside the name).
final List<DanaviewMenuEntry> _menu = [DanaviewMenuItem(label: 'Open', onTap: () {})];

/// Two Projects screen cards laid out as the screen lays them out on a phone: the page gutter,
/// two columns, 12 pt between them.
Widget _projectsGrid() => Scaffold(
      backgroundColor: DanaviewColors.background,
      body: Padding(
        padding: projectsInsets(_phoneWidth).copyWith(top: 100),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(child: ProjectCard(summary: _summary('a', 'Trip'), now: _now, menuEntries: _menu)),
            const SizedBox(width: 12),
            Expanded(child: ProjectCard(summary: _summary('b', 'Party'), now: _now, menuEntries: _menu)),
          ],
        ),
      ),
    );

/// A card's rect and the rects of its name and meta texts, relative to the card.
({Size card, Rect name, Rect meta}) _measure(WidgetTester tester, Finder card, String name, String meta) {
  final box = tester.getRect(card);
  Rect rel(Finder f) => tester.getRect(find.descendant(of: card, matching: f)).shift(-box.topLeft);
  return (card: box.size, name: rel(find.text(name)), meta: rel(find.text(meta)));
}

TextStyle _style(WidgetTester tester, Finder card, String text) =>
    tester.widget<Text>(find.descendant(of: card, matching: find.text(text))).style!;

void main() {
  testWidgets('402 pt: the hub cards are the Projects screen cards (size, poster, name, meta)', (tester) async {
    tester.view.devicePixelRatio = 3;
    tester.view.physicalSize = const Size(_phoneWidth * 3, 874 * 3);
    addTearDown(tester.view.reset);
    const meta = '1:24 · 9:16 · Edited 2 h ago';

    await tester.pumpWidget(_app(_projectsGrid()));
    await tester.pump();
    final projectsCard = find.byKey(const ValueKey('project-card-a'));
    final projects = _measure(tester, projectsCard, 'Trip', meta);
    final projectsName = _style(tester, projectsCard, 'Trip');
    final projectsMeta = _style(tester, projectsCard, meta);

    await tester.pumpWidget(_app(
      const EditHubScreen(showVideo: true, showFiles: false),
      overrides: [
        homeProjectsProvider.overrideWithValue([_project('a', 'Trip'), _project('b', 'Party'), _project('c', 'Hike')]),
        homeProjectsClockProvider.overrideWithValue(() => _now),
      ],
    ));
    await tester.pump();
    final row = find.byKey(EditHubKeys.projectsRow);
    expect(row, findsOneWidget);
    final hubCard = find.descendant(of: row, matching: find.byKey(const ValueKey('home-project-a')));
    final hub = _measure(tester, hubCard, 'Trip', meta);

    // A Projects grid column on a 402 pt phone: (402 − 2 × 16 − 12) / 2.
    expect(homeProjectCardWidth(_phoneWidth - 32), 179);
    expect(hub.card.width, moreOrLessEquals(179));
    expect(hub.card, projects.card);
    // The name and meta start at the same place; the Projects card's More button only narrows them.
    expect(hub.name.topLeft, projects.name.topLeft);
    expect(hub.name.height, projects.name.height);
    expect(hub.meta.topLeft, projects.meta.topLeft);
    expect(hub.meta.height, projects.meta.height);
    expect(_style(tester, hubCard, 'Trip'), projectsName);
    expect(_style(tester, hubCard, meta), projectsMeta);
    // The 16:9 poster area spans the card's width.
    final poster = tester.getRect(find.descendant(of: hubCard, matching: find.byType(AspectRatio)).first);
    expect(poster.width, moreOrLessEquals(179));
    expect(poster.height, moreOrLessEquals(179 * 9 / 16));
    expect(find.descendant(of: row, matching: find.byType(HomeProjectCard)), findsNWidgets(3));
    expect(tester.takeException(), isNull);
  });

  testWidgets('a hub card opens its project', (tester) async {
    final opened = <String>[];
    await tester.pumpWidget(_app(
      EditHubScreen(showVideo: true, showFiles: false, onOpenProject: opened.add),
      overrides: [
        homeProjectsProvider.overrideWithValue([_project('a', 'Trip')]),
        homeProjectsClockProvider.overrideWithValue(() => _now),
      ],
    ));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('home-project-a')));
    expect(opened, ['a']);
  });
}
