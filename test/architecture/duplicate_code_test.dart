// Nothing written twice (ENGINE_TODO §7.2): no block of 15 or more lines of shipped Dart code may
// appear in two places. The copies that existed when the check arrived are listed in
// duplicate_code_known.txt and are fixed by moving the code to its one home; the list only shrinks,
// so a fixed copy must also leave the list.
@TestOn('vm')
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'duplicate_code.dart';

void main() {
  final root = Directory.current;
  final known = File('${root.path}/test/architecture/duplicate_code_known.txt');
  final listed = <String>{
    for (final line in known.existsSync() ? known.readAsLinesSync() : const <String>[])
      if (line.trim().isNotEmpty && !line.startsWith('#')) line.split(RegExp(r'\s+')).first,
  };
  final copies = findDuplicates(root, shippedDartFiles(root));

  test('no new copy of 15 or more lines', () {
    final fresh = [for (final d in copies) if (!listed.contains(d.key)) d];
    expect(fresh, isEmpty,
        reason: 'Move the code to its one home instead of copying it (ENGINE_TODO §7.2):\n${fresh.join('\n')}');
  });

  test('every listed copy still exists (fixed copies leave the list)', () {
    final present = {for (final d in copies) d.key};
    expect(listed.difference(present), isEmpty);
  });

  test('the finder catches a renamed copy and ignores comments and repetitive runs', () {
    final dir = Directory.systemTemp.createTempSync('dup_check_');
    addTearDown(() => dir.deleteSync(recursive: true));
    const body = '''
int score(List<int> values, int bonus) {
  var total = 0;
  for (final v in values) {
    if (v.isEven) {
      total += v * 2;
    } else if (v > 10) {
      total -= v ~/ 3;
    } else {
      total += bonus;
    }
  }
  final capped = total.clamp(-1000, 1000);
  if (capped == 0) return bonus;
  return capped + values.length;
}
''';
    final renamed = body.replaceAll('total', 'sum').replaceAll('capped', 'limited').replaceAll('  var', '  // a comment\n  var');
    File('${dir.path}/a.dart').writeAsStringSync(body);
    File('${dir.path}/b.dart').writeAsStringSync(renamed);
    File('${dir.path}/c.dart').writeAsStringSync([for (var i = 0; i < 40; i++) '  final double f$i;'].join('\n'));
    File('${dir.path}/d.dart').writeAsStringSync([for (var i = 0; i < 40; i++) '  final double g$i;'].join('\n'));
    final found = findDuplicates(dir, ['a.dart', 'b.dart', 'c.dart', 'd.dart'], minLines: 12, window: 20);
    expect(found, hasLength(1));
    expect({found.single.a.path, found.single.b.path}, {'a.dart', 'b.dart'});
  });
}
