// DanaviewIcons are drawn from paths by DanaviewIcon. A plain Flutter `Icon(...)` draws their
// private-use code point as text in a font the app doesn't bundle, and iOS then shows its legacy
// emoji for it ("add" became a pig, the chevron a four-leaf clover). App code uses DanaviewIcon.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('app code never builds a plain Icon widget', () {
    final root = Directory('../..').absolute;
    final dirs = [
      Directory('${root.path}/lib'),
      ...Directory('${root.path}/packages')
          .listSync()
          .whereType<Directory>()
          .map((d) => Directory('${d.path}/lib')),
    ].where((d) => d.existsSync());
    final plain = RegExp(r'(?<![A-Za-z0-9_.])Icon\(');
    final hits = <String>[];
    for (final dir in dirs) {
      for (final file in dir.listSync(recursive: true).whereType<File>()) {
        if (!file.path.endsWith('.dart')) continue;
        final lines = file.readAsLinesSync();
        for (var i = 0; i < lines.length; i++) {
          final line = lines[i].trimLeft();
          if (line.startsWith('//')) continue;
          if (plain.hasMatch(line)) hits.add('${file.path.substring(root.path.length)}:${i + 1}');
        }
      }
    }
    expect(hits, isEmpty, reason: 'use DanaviewIcon instead of Icon');
  });
}
