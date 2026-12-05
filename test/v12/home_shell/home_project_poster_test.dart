// A Home or Library project card's poster: the editor rewrites the poster file in place on each
// save, so the card keys the picture by the project's last edit and shows the new poster, not the
// one the image cache decoded before.

// ignore_for_file: implementation_imports

import 'package:dovo_features/dovo_features.dart';
import 'package:dovo_features/src/library/home/home_projects.dart' show HomePosterImage;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  testWidgets('a project saved again reads its poster again', (tester) async {
    final first = DateTime.utc(2026, 12, 6, 10);
    final now = DateTime.utc(2026, 12, 6, 12);
    Widget card(DateTime updatedAt) => MaterialApp(
          theme: DovoTheme.darkTheme,
          home: Center(
            child: SizedBox(
              width: 240,
              child: HomeProjectCard(
                project: HomeProject(id: 'p', name: 'Trip', updatedAt: updatedAt, thumbnailPath: '/projects/p/poster.jpg'),
                now: now,
              ),
            ),
          ),
        );
    ImageProvider poster() {
      final image = tester.widget<Image>(find.descendant(of: find.byType(HomeProjectCard), matching: find.byType(Image)));
      return (image.image as ResizeImage).imageProvider;
    }

    await tester.pumpWidget(card(first));
    final before = poster();
    expect(before, isA<HomePosterImage>());

    // Rebuilt for the same edit (a scroll, a rotation): the same picture, from the cache.
    await tester.pumpWidget(card(first));
    expect(poster(), before);

    // Saved again: same file, newer edit, so it is a new image to the cache.
    await tester.pumpWidget(card(first.add(const Duration(minutes: 5))));
    final after = poster();
    expect(after, isNot(before));
    expect((after as HomePosterImage).file.path, '/projects/p/poster.jpg');
  });
}
