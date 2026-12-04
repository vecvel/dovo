// OWNER: AIS-23
//
// The committed font fixtures (test/core/fixtures/fonts/) are the builder's outputs. Regenerate them
// with `DOVO_REGEN_FONT_FIXTURES=1 flutter test test/core/formats/sfnt/fixtures_test.dart`.

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'support/sfnt_builder.dart';

void main() {
  final dir = p.join('test', 'core', 'fixtures', 'fonts');
  final regenerate = Platform.environment['DOVO_REGEN_FONT_FIXTURES'] == '1';

  for (final MapEntry(key: name, value: recipe) in standardFixtures.entries) {
    test('$name matches the builder', () {
      final built = buildSfnt(recipe);
      final file = File(p.join(dir, name));
      if (regenerate) file.writeAsBytesSync(built);
      expect(file.readAsBytesSync(), built, reason: 'regenerate the fixtures (see the file header)');
    });
  }

  test('the OFL fixture ships with its licence', () {
    expect(File(p.join(dir, 'BebasNeue-Regular.ttf')).existsSync(), isTrue);
    expect(File(p.join(dir, 'BebasNeue-OFL.txt')).readAsStringSync(), contains('SIL Open Font License'));
  });
}
