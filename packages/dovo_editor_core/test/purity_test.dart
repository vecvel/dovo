// OWNER: CORE-01
//
// ARCH §4.2 rule 2: dovo_editor_core depends on no Flutter or dovo_* package except dovo_data's
// undo history and file helper barrels and dovo_render's pure barrels (plan, photo, beauty), and
// uses dart:io / dart:isolate only under lib/src/store/. Also guards the package contract of
// CORE-01: exact dependencies, strict analysis, barrels that export every source file, and the
// D-33 OWNER header.

import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:test/test.dart';

/// The imports of other dovo packages that core may use: the shared undo history, the generic
/// file helpers and the pure render contract data (no Flutter).
const allowedDovoBarrels = {
  'package:dovo_data/history.dart',
  'package:dovo_data/files.dart',
  'package:dovo_render/plan.dart',
  'package:dovo_render/photo.dart',
  'package:dovo_render/beauty.dart',
};

/// Violations in one source file (path relative to the package root, `/`-separated).
List<String> purityViolations(String relPath, String source) {
  final out = <String>[];
  final directive = RegExp(r'''^\s*(?:import|export)\s+['"]([^'"]+)['"]''', multiLine: true);
  final inStore = relPath.startsWith('lib/src/store/') || relPath == 'lib/store.dart';
  for (final m in directive.allMatches(source)) {
    final uri = m[1]!;
    if (uri.startsWith('package:flutter')) out.add('$relPath imports $uri');
    if (uri.startsWith('package:dovo_') && !uri.startsWith('package:dovo_editor_core/') && !allowedDovoBarrels.contains(uri)) {
      out.add('$relPath imports $uri');
    }
    if ((uri == 'dart:io' || uri == 'dart:isolate') && !inStore) {
      out.add('$relPath imports $uri outside lib/src/store/');
    }
  }
  return out;
}

Iterable<File> _dartFiles(String dir) => Directory(dir)
    .listSync(recursive: true)
    .whereType<File>()
    .where((f) => f.path.endsWith('.dart'));

String _rel(File f) => f.path.replaceAll(r'\', '/');

void main() {
  test('lib/ is pure', () {
    final violations = <String>[];
    for (final f in _dartFiles('lib')) {
      violations.addAll(purityViolations(_rel(f), f.readAsStringSync()));
    }
    expect(violations, isEmpty);
  });

  test('no dovo_data import but the history and files barrels, anywhere in the package', () {
    final other = RegExp(r'''^\s*(?:import|export)\s+['"](package:dovo_data/[^'"]+)['"]''', multiLine: true);
    final found = [
      for (final dir in ['lib', 'test', 'tool'])
        if (Directory(dir).existsSync())
          for (final f in _dartFiles(dir))
            for (final m in other.allMatches(f.readAsStringSync()))
              if (!allowedDovoBarrels.contains(m[1])) '${_rel(f)} imports ${m[1]}',
    ];
    expect(found, isEmpty);
  });

  group('scanner catches the negative fixtures in test/fixtures/purity/', () {
    String fixture(String name) => File('test/fixtures/purity/$name.dart.fixture').readAsStringSync();

    test('flutter import', () => expect(purityViolations('lib/src/model/x.dart', fixture('flutter_import')), hasLength(1)));
    test('flutter_test import', () => expect(purityViolations('lib/src/model/x.dart', fixture('flutter_test_import')), hasLength(1)));
    test('dovo_* import', () => expect(purityViolations('lib/src/ops/x.dart', fixture('dovo_package_import')), hasLength(1)));
    test('the history and files barrels are the only dovo_data imports allowed', () {
      expect(purityViolations('lib/src/session/x.dart', fixture('dovo_data_history_import')), isEmpty);
      expect(purityViolations('lib/src/session/x.dart', fixture('dovo_data_files_import')), isEmpty);
      expect(purityViolations('lib/src/session/x.dart', fixture('dovo_data_history_internals_import')), hasLength(1));
    });
    test("dovo_render's pure barrels are allowed, its Flutter contract is not", () {
      expect(purityViolations('lib/src/plan/x.dart', fixture('dovo_render_pure_import')), isEmpty);
      expect(purityViolations('lib/src/plan/x.dart', fixture('dovo_render_contract_import')), hasLength(1));
    });
    test('dart:io outside store', () => expect(purityViolations('lib/src/plan/x.dart', fixture('dart_io_import')), hasLength(1)));
    test('dart:isolate export outside store', () => expect(purityViolations('lib/src/eval/x.dart', fixture('dart_isolate_export')), hasLength(1)));
    test('dart:io inside store is allowed', () => expect(purityViolations('lib/src/store/x.dart', fixture('dart_io_import')), isEmpty));
    test('dart:io in the store barrel is allowed', () => expect(purityViolations('lib/store.dart', fixture('dart_io_import')), isEmpty));
    test('clean file passes (self import allowed)', () => expect(purityViolations('lib/src/model/x.dart', fixture('clean')), isEmpty));
  });

  group('package contract (CORE-01)', () {
    test('dependencies are exactly meta, collection, crypto, path, characters, dovo_data, dovo_render; dev: test, json_schema, lints', () {
      final pubspec = File('pubspec.yaml').readAsStringSync();
      final deps = _section(pubspec, 'dependencies');
      expect(deps.toSet(), {'meta', 'collection', 'crypto', 'path', 'characters', 'dovo_data', 'dovo_render'});
      final dev = _section(pubspec, 'dev_dependencies');
      expect(dev.toSet(), {'test', 'json_schema', 'lints'});
      expect(pubspec, isNot(contains('flutter:')));
      expect(pubspec, isNot(contains('sdk: flutter')));
    });

    test('analysis is strict', () {
      final options = File('analysis_options.yaml').readAsStringSync();
      for (final flag in ['strict-casts', 'strict-inference', 'strict-raw-types']) {
        expect(options, matches(RegExp('$flag:\\s*true')));
      }
    });

    test('the seven barrels exist and no other barrel is public', () {
      final barrels = Directory('lib')
          .listSync()
          .whereType<File>()
          .map((f) => f.uri.pathSegments.last)
          .where((n) => n.endsWith('.dart'))
          .toSet();
      // `testing.dart` is the CORE-25 in-memory fake barrel (ARCH §4.6 `FakeProjectRepository`);
      // `render_cache.dart` is the CORE-37 render-preview cache barrel (ARCH §4.3, D-45).
      expect(barrels, containsAll(['model.dart', 'ops.dart', 'eval.dart', 'formats.dart', 'plan.dart', 'codec.dart', 'store.dart']));
      expect(barrels.difference({'model.dart', 'ops.dart', 'eval.dart', 'formats.dart', 'plan.dart', 'codec.dart', 'store.dart', 'testing.dart', 'render_cache.dart'}), isEmpty);
    });

    test('every file under lib/src is reachable from a barrel (export or part)', () {
      final exported = <String>{};
      void walk(String path) {
        final source = File(path).readAsStringSync();
        for (final m in RegExp(r'''^(?:export|part)\s+'([^']+)'(?:\s+(?:show|hide)\s+[^;]+)?;''', multiLine: true).allMatches(source)) {
          final target = m[1]!;
          if (target.startsWith('package:') || target.startsWith('dart:')) continue;
          final rel = p.posix.normalize(p.posix.join(p.posix.dirname(path), target));
          if (exported.add(rel)) walk(rel);
        }
      }

      for (final b in ['model', 'ops', 'eval', 'formats', 'plan', 'codec', 'store', 'render_cache', 'testing']) {
        walk('lib/$b.dart');
      }
      final all = _dartFiles('lib/src').map(_rel).toSet();
      expect(all.difference(exported), isEmpty, reason: 'files not reachable from a barrel');
      expect(exported.difference(all), isEmpty, reason: 'barrels export missing files');
    });

    test('every lib file carries an OWNER header (D-33)', () {
      final missing = [
        for (final f in _dartFiles('lib'))
          if (!f.readAsStringSync().startsWith('// OWNER: ')) _rel(f),
      ];
      expect(missing, isEmpty);
    });
  });
}

/// Names under a top-level `<section>:` key of a pubspec (two-space indented `name:` lines).
List<String> _section(String pubspec, String section) {
  final lines = pubspec.split('\n');
  final start = lines.indexWhere((l) => l == '$section:');
  expect(start, greaterThanOrEqualTo(0), reason: 'pubspec has no $section');
  final names = <String>[];
  for (var i = start + 1; i < lines.length; i++) {
    final line = lines[i];
    if (line.isNotEmpty && !line.startsWith(' ') && !line.startsWith('#')) break;
    final m = RegExp(r'^  (\w+):').firstMatch(line);
    if (m != null) names.add(m[1]!);
  }
  return names;
}
