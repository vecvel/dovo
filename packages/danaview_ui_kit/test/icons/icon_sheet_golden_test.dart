import 'dart:io';

import 'package:danaview_ui_kit/danaview_ui_kit.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Every Danaview icon at 24 pt (empty states, the large size) and 15 pt (list icon tiles, the
/// smallest), with its name: one 2x sheet for review, `goldens/icon_sheet.png`.
void main() {
  testWidgets('icon sheet', (tester) async {
    await _loadFigtree();
    const columns = 8;
    const cell = Size(132, 84);
    final rows = (DanaviewIcons.values.length / columns).ceil();
    final size = Size(columns * cell.width + 32, rows * cell.height + 32);
    tester.view.physicalSize = size;
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        debugShowCheckedModeBanner: false,
        theme: DanaviewTheme.darkTheme,
        home: RepaintBoundary(
          key: const ValueKey('sheet'),
          child: Material(
            color: DanaviewColors.background,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Wrap(
                children: [
                  for (final icon in DanaviewIcons.values)
                    SizedBox.fromSize(
                      size: cell,
                      child: Column(
                        mainAxisAlignment: MainAxisAlignment.center,
                        children: [
                          Row(
                            mainAxisAlignment: MainAxisAlignment.center,
                            crossAxisAlignment: CrossAxisAlignment.end,
                            children: [
                              DanaviewIcon(icon, size: 24, color: DanaviewColors.textPrimary),
                              const SizedBox(width: 10),
                              DanaviewIcon(icon, size: 15, color: DanaviewColors.textPrimary),
                            ],
                          ),
                          const SizedBox(height: 10),
                          Text(
                            icon.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: DanaviewTextStyles.caption.copyWith(color: DanaviewColors.textSecondary),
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
  final loader = FontLoader(DanaviewFonts.family);
  for (final w in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
    final bytes = File('fonts/Figtree-$w.ttf').readAsBytesSync();
    loader.addFont(Future.value(ByteData.sublistView(bytes)));
  }
  await loader.load();
}
