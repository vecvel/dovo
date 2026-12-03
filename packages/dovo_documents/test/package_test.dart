// OWNER: INT-101
//
// The package contract of dovo_documents: strict analysis, the plugin declaration, D-33 OWNER
// headers and barrels that reach every lib/src file of their own folder (Pigeon output stays
// private). The dependency rules for the manifest and for each folder are in
// test/architecture/dependency_rules_test.dart at the repo root.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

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
  const folders = ['viewers', 'pdf'];

  test('analysis is strict', () {
    final options = File('analysis_options.yaml').readAsStringSync();
    for (final flag in ['strict-casts', 'strict-inference', 'strict-raw-types']) {
      expect(options, matches(RegExp('$flag:\\s*true')));
    }
    expect(options, contains('public_member_api_docs'));
  });

  test('the manifest declares the plugin on android, ios and macos (DovoDocumentsPlugin)', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final plugin = pubspec.substring(pubspec.indexOf('\nflutter:\n'));
    for (final platform in ['android', 'ios', 'macos']) {
      expect(plugin, contains('      $platform:\n'), reason: platform);
    }
    expect(RegExp('pluginClass: DovoDocumentsPlugin\n').allMatches(plugin), hasLength(3));
  });

  test('every lib/ file carries an OWNER header (D-33)', () {
    final missing = [
      for (final f in _dartFiles('lib'))
        if (!f.contains('/pigeon/') && !RegExp(r'^// OWNER: [A-Z]+-\d+A?\n').hasMatch(File(f).readAsStringSync())) f,
    ];
    expect(missing, isEmpty);
  });

  test('the barrels are one per folder', () {
    final barrels = [for (final f in Directory('lib').listSync().whereType<File>()) f.path.replaceAll(r'\', '/')]..sort();
    expect(barrels, [for (final folder in folders) 'lib/$folder.dart']..sort());
    final dirs = [for (final d in Directory('lib/src').listSync().whereType<Directory>()) d.path.replaceAll(r'\', '/')]..sort();
    expect(dirs, [for (final folder in folders) 'lib/src/$folder']..sort());
  });

  test('each barrel reaches every file of its folder and only existing files of it (Pigeon output stays private)', () {
    for (final folder in folders) {
      final barrel = 'lib/$folder.dart';
      final reached = _reachable(barrel).difference({barrel});
      for (final f in reached) {
        expect(File(f).existsSync(), isTrue, reason: '$barrel exports missing $f');
        expect(f, startsWith('lib/src/$folder/'), reason: '$barrel exports $f from another folder');
        expect(f, isNot(contains('/pigeon/')), reason: '$barrel exports Pigeon output');
      }
      final src = _dartFiles('lib/src/$folder').where((f) => !f.contains('/pigeon/')).toSet();
      expect(src.difference(reached), isEmpty, reason: '$folder files no barrel reaches');
    }
  });
}
