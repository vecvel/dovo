import 'dart:io';

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Every Dovo icon at 24 pt (empty states, the large size) and 15 pt (list icon tiles, the
/// smallest), with its name: one 2x sheet for review, `goldens/icon_sheet.png`.
void main() {
  testWidgets('icon sheet', (tester) async {
    await _loadFigtree();
    const columns = 8;
    const cell = Size(132, 84);
    final rows = (DovoIcons.values.length / columns).ceil();
    final size = Size(columns * cell.width + 32, rows * cell.height + 32);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: DovoTheme.darkTheme,
        home: RepaintBoundary(
          key: const ValueKey('sheet'),
          child: Material(
            color: DovoColors.background,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Wrap(
                children: [
                  for (final icon in DovoIcons.values)
                    SizedBox.fromSize(
                      size: cell,
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              DovoIcon(icon, size: 24, color: DovoColors.textPrimary),
                              const SizedBox(width: 10),
                              DovoIcon(icon, size: 15, color: DovoColors.textPrimary),
                            ],
                          ),
                          const SizedBox(height: 10),
                          Text(
                            icon.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: DovoTextStyles.caption.copyWith(color: DovoColors.textSecondary),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
    // Captured at 2x, the way a phone shows it.
    final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(const ValueKey('sheet')));
    final image = (await tester.runAsync(() => boundary.toImage(pixelRatio: 2)))!;
    addTearDown(image.dispose);
    await expectLater(image, matchesGoldenFile('../goldens/icon_sheet.png'));
  });
}

Future<void> _loadFigtree() async {
  final loader = FontLoader(DovoFonts.family);
  for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
    final bytes = File('fonts/Figtree-$w.ttf').readAsBytesSync();
    loader.addFont(Future.value(ByteData.sublistView(bytes)));
  }
  await loader.load();
}
