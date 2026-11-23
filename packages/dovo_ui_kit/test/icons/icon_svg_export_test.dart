import 'dart:io';

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_test/flutter_test.dart';

/// `assets/icons/svg/<name>.svg` must match [DovoIcons]. `bash scripts/icons/export_svgs.sh`
/// (this test with --update-goldens) rewrites them.
void main() {
  final dir = Directory('../../assets/icons/svg');

  test('the exported SVGs match DovoIcons', () {
    final expected = {
      for (final icon in DovoIcons.values) '${icon.name}.svg': dovoIconSvg(icon.drawing),
    };
    final existing = dir.existsSync()
        ? {for (final f in dir.listSync().whereType<File>().where((f) => f.path.endsWith('.svg'))) f.uri.pathSegments.last: f}
        : <String, File>{};

    if (autoUpdateGoldenFiles) {
      dir.createSync(recursive: true);
      for (final MapEntry(:key, :value) in expected.entries) {
        File('${dir.path}/$key').writeAsStringSync(value);
      }
      for (final stale in existing.keys.where((k) => !expected.containsKey(k))) {
        existing[stale]!.deleteSync();
      }
      return;
    }

    final problems = [
      for (final MapEntry(:key, :value) in expected.entries)
        if (existing[key] == null)
          '$key is missing'
        else if (existing[key]!.readAsStringSync() != value)
          '$key differs from its path data',
      for (final stale in existing.keys.where((k) => !expected.containsKey(k))) '$stale has no icon',
    ];
    expect(problems, isEmpty, reason: 'Run bash scripts/icons/export_svgs.sh');
  });
}
