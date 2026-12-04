// The package contract of dovo_data: the Android SQLite build is the library the bindings open, and
// each barrel exports only its own folder. The dependency rules for the manifest and the folders
// are rule B in test/architecture/dependency_rules_test.dart at the repo root.

@TestOn('vm')
library;

import 'dart:io';

import 'package:test/test.dart';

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
  test('the manifest declares the Android FFI plugin, and CMake builds the library the bindings open', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    expect(pubspec.substring(pubspec.indexOf('\nflutter:\n')), contains('      android:\n        ffiPlugin: true\n'));
    expect(File('android/build.gradle.kts').readAsStringSync(), contains('path = file("../src/CMakeLists.txt")'));
    expect(File('src/CMakeLists.txt').readAsStringSync(), contains('add_library(dovo_sqlite SHARED'));
    expect(File('lib/src/sqlite/bindings.dart').readAsStringSync(), contains("'libdovo_sqlite.so'"));
  });

  test('the barrels reach only existing files of their own folder', () {
    for (final area in ['data', 'domain', 'sqlite', 'history', 'download']) {
      final barrel = 'lib/$area.dart';
      for (final f in _reachable(barrel).difference({barrel})) {
        expect(File(f).existsSync(), isTrue, reason: '$barrel exports missing $f');
        expect(f, startsWith('lib/src/$area/'), reason: '$barrel exports $f from another folder');
      }
    }
  });
}
