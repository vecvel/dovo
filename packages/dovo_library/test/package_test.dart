// The package contract of dovo_library: strict analysis, the plugin declaration, D-33 OWNER headers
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

  test('the manifest declares the plugin on android, ios and macos (DovoLibraryPlugin)', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final plugin = pubspec.substring(pubspec.indexOf('\nflutter:\n'));
    for (final platform in ['android', 'ios', 'macos']) {
      expect(plugin, contains('      $platform:\n'), reason: platform);
    }
    expect(RegExp('pluginClass: DovoLibraryPlugin\n').allMatches(plugin), hasLength(3));
  });

  test('every lib/ file carries an OWNER header (D-33)', () {
    final missing = [
      for (final f in _dartFiles('lib'))
        if (!f.endsWith('.g.dart') && !RegExp(r'^// OWNER: [A-Z]+-\d+A?[ ,\n]').hasMatch(File(f).readAsStringSync())) f,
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

  test('the barrels reach every lib/src file (pigeon output stays private)', () {
    for (final area in ['core', 'native', 'downloads', 'search']) {
      final reached = {..._reachable('lib/$area.dart'), if (File('lib/${area}_testing.dart').existsSync()) ..._reachable('lib/${area}_testing.dart')};
      final src = _dartFiles('lib/src/$area').where((f) => !f.contains('/pigeon/')).toSet();
      expect(src.difference(reached), isEmpty, reason: '$area files no barrel reaches');
      expect(reached.where((f) => f.contains('/pigeon/')), isEmpty, reason: '$area exports pigeon output');
    }
  });

  test('fakes are exported by the testing barrels only', () {
    for (final area in ['core', 'search']) {
      final fakes = _dartFiles('lib/src/$area/fake').toSet();
      expect(_reachable('lib/$area.dart').intersection(fakes), isEmpty, reason: area);
      expect(_reachable('lib/${area}_testing.dart'), containsAll(fakes), reason: area);
    }
  });
}
