// The package contract of dovo_ai: strict analysis, the plugin declaration, D-33 OWNER headers
// and barrels that reach every lib/src file. The dependency rules for the manifest and for each
// folder are in test/architecture/dependency_rules_test.dart at the repo root.

@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

List<String> _dartFiles(String dir) => Directory(dir)
    .listSync(recursive: true)
    .whereType<File>()
    .where((f) => f.path.endsWith('.dart'))
    .map((f) => f.path.replaceAll(r'\', '/'))
    .toList()
  ..sort();

/// Every file reachable from [entry] through relative `export` directives.
Set<String> _reachable(String entry) {
  final out = <String>{};
  void walk(String path) {
    if (!out.add(path)) return;
    final file = File(path);
    if (!file.existsSync()) return;
    for (final m in RegExp(r"^export '([^':]+)'", multiLine: true).allMatches(file.readAsStringSync())) {
      walk(Uri.file(path).resolve(m[1]!).toFilePath().replaceAll(r'\', '/').replaceFirst(RegExp('^.*?(?=lib/)'), ''));
    }
  }

  walk(entry);
  return out;
}

void main() {
  final barrels = [for (final f in Directory('lib').listSync().whereType<File>()) f.path.replaceAll(r'\', '/')]..sort();

  test('analysis is strict', () {
    final options = File('analysis_options.yaml').readAsStringSync();
    for (final flag in ['strict-casts', 'strict-inference', 'strict-raw-types']) {
      expect(options, matches(RegExp('$flag:\\s*true')));
    }
    expect(options, contains('public_member_api_docs'));
  });

  test('the manifest declares the plugin on android and ios (DovoAiPlugin)', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final plugin = pubspec.substring(pubspec.indexOf('\nflutter:\n'));
    for (final platform in ['android', 'ios']) {
      expect(plugin, contains('      $platform:\n'), reason: platform);
    }
    expect(RegExp('pluginClass: DovoAiPlugin\n').allMatches(plugin), hasLength(2));
  });

  test('every lib/ file carries an OWNER header (D-33)', () {
    final missing = [
      for (final f in _dartFiles('lib'))
        if (!f.endsWith('.g.dart') && !f.contains('/pigeon/') && !RegExp(r'^// OWNER: [A-Z]+-\d+A?[ \n]').hasMatch(File(f).readAsStringSync())) f,
    ];
    expect(missing, isEmpty);
  });

  test('the barrels reach only existing files, and each folder only through its own barrels', () {
    for (final barrel in barrels) {
      final area = RegExp(r'^lib/([a-z]+)(_testing)?\.dart$').firstMatch(barrel)![1]!;
      for (final f in _reachable(barrel).difference({barrel})) {
        expect(File(f).existsSync(), isTrue, reason: '$barrel exports missing $f');
        expect(f.startsWith('lib/src/$area/') || f == 'lib/$area.dart', isTrue, reason: '$barrel exports $f from another folder');
      }
    }
  });

  test('providers: fakes are exported by the testing barrel only, the rest by the public one', () {
    final all = _dartFiles('lib/src/providers').toSet();
    final fakes = all.where((f) => f.startsWith('lib/src/providers/fake/')).toSet();
    expect(_reachable('lib/providers.dart').difference({'lib/providers.dart'}), all.difference(fakes));
    expect(_reachable('lib/providers_testing.dart').difference({'lib/providers_testing.dart'}), fakes);
  });

  test('studio and faces: the barrels reach every lib/src file (pigeon output stays private)', () {
    for (final area in ['studio', 'faces']) {
      final reached = {..._reachable('lib/$area.dart'), if (File('lib/${area}_testing.dart').existsSync()) ..._reachable('lib/${area}_testing.dart')};
      final src = _dartFiles('lib/src/$area').where((f) => !f.contains('/pigeon/')).toSet();
      expect(src.difference(reached), isEmpty, reason: '$area files no barrel reaches');
    }
  });
}
