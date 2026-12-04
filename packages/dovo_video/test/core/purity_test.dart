// OWNER: CORE-01
//
// ARCH §4.2 rule 2 for the core folder of dovo_video (lib/src/core/, lib/core/): no Flutter, no
// dovo_* package except dovo_data's undo history and file helper barrels and dovo_render's pure
// barrels (plan, photo, beauty), nothing of the editor or Auto captions of its own package, only
// meta, collection, crypto, path and characters besides, and dart:io / dart:isolate only under
// lib/src/core/store/. The core's tests and tools run without Flutter too. Also guards the folder
// contract of CORE-01: strict analysis, barrels that export every source file, and the D-33 OWNER
// header. The repo's architecture test checks the same folder as rule 2.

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

/// The other packages core lib/ code may import.
const allowedPackages = {'meta', 'collection', 'crypto', 'path', 'characters'};

/// The core's own folders in lib/.
bool _inCore(String relPath) => relPath.startsWith('lib/src/core/') || relPath.startsWith('lib/core/');

/// Violations in one core lib/ file (path relative to the package root, `/`-separated).
List<String> purityViolations(String relPath, String source) {
  final out = <String>[];
  final directive = RegExp(r'''^\s*(?:import|export)\s+['"]([^'"]+)['"]''', multiLine: true);
  final inStore = relPath.startsWith('lib/src/core/store/') || relPath == 'lib/core/store.dart';
  for (final m in directive.allMatches(source)) {
    final uri = m[1]!;
    final pkg = RegExp(r'^package:([^/]+)/').firstMatch(uri)?[1];
    if (pkg == null && !uri.startsWith('dart:')) {
      final target = p.posix.normalize(p.posix.join(p.posix.dirname(relPath), uri));
      if (!_inCore(target)) out.add('$relPath imports $uri outside the core');
    } else if (pkg == 'dovo_video') {
      if (!uri.startsWith('package:dovo_video/core/') && !uri.startsWith('package:dovo_video/src/core/')) out.add('$relPath imports $uri');
    } else if (pkg != null && pkg.startsWith('dovo_')) {
      if (!allowedDovoBarrels.contains(uri)) out.add('$relPath imports $uri');
    } else if (pkg != null && !allowedPackages.contains(pkg)) {
      out.add('$relPath imports $uri');
    }
    if ((uri == 'dart:io' || uri == 'dart:isolate') && !inStore) {
      out.add('$relPath imports $uri outside lib/src/core/store/');
    }
  }
  return out;
}

Iterable<File> _dartFiles(String dir) => Directory(dir)
    .listSync(recursive: true)
    .whereType<File>()
    .where((f) => f.path.endsWith('.dart'));

String _rel(File f) => f.path.replaceAll(r'\', '/');

const _coreDirs = ['lib/src/core', 'lib/core'];
const _coreDevDirs = ['test/core', 'tool/core'];

void main() {
  test('the core folder of lib/ is pure', () {
    final violations = <String>[];
    for (final dir in _coreDirs) {
      for (final f in _dartFiles(dir)) {
        violations.addAll(purityViolations(_rel(f), f.readAsStringSync()));
      }
    }
    expect(violations, isEmpty);
  });

  test("the core's tests and tools import no Flutter and nothing of the editor", () {
    final directive = RegExp(r'''^\s*(?:import|export)\s+['"]([^'"]+)['"]''', multiLine: true);
    final found = [
      for (final dir in _coreDevDirs)
        for (final f in _dartFiles(dir))
          for (final m in directive.allMatches(f.readAsStringSync()))
            if (m[1]!.startsWith('package:flutter') ||
                m[1] == 'dart:ui' ||
                (m[1]!.startsWith('package:dovo_video/') &&
                    !m[1]!.startsWith('package:dovo_video/core/') &&
                    !m[1]!.startsWith('package:dovo_video/src/core/')))
              '${_rel(f)} imports ${m[1]}',
    ];
    expect(found, isEmpty);
  });

  test('no dovo_data import but the history and files barrels, anywhere in the core', () {
    final other = RegExp(r'''^\s*(?:import|export)\s+['"](package:dovo_data/[^'"]+)['"]''', multiLine: true);
    final found = [
      for (final dir in [..._coreDirs, ..._coreDevDirs])
        for (final f in _dartFiles(dir))
          for (final m in other.allMatches(f.readAsStringSync()))
            if (!allowedDovoBarrels.contains(m[1])) '${_rel(f)} imports ${m[1]}',
    ];
    expect(found, isEmpty);
  });

  group('scanner catches the negative fixtures in test/core/fixtures/purity/', () {
    String fixture(String name) => File('test/core/fixtures/purity/$name.dart.fixture').readAsStringSync();

    test('flutter import', () => expect(purityViolations('lib/src/core/model/x.dart', fixture('flutter_import')), hasLength(1)));
    test('flutter_test import', () => expect(purityViolations('lib/src/core/model/x.dart', fixture('flutter_test_import')), hasLength(1)));
    test('dovo_* import', () => expect(purityViolations('lib/src/core/ops/x.dart', fixture('dovo_package_import')), hasLength(1)));
    test('the editor of the same package, by package and relative import', () {
      expect(purityViolations('lib/src/core/model/x.dart', fixture('editor_import')), hasLength(2));
    });
    test('a package outside the allowed list', () => expect(purityViolations('lib/src/core/ops/x.dart', fixture('third_party_import')), hasLength(1)));
    test('the history and files barrels are the only dovo_data imports allowed', () {
      expect(purityViolations('lib/src/core/session/x.dart', fixture('dovo_data_history_import')), isEmpty);
      expect(purityViolations('lib/src/core/session/x.dart', fixture('dovo_data_files_import')), isEmpty);
      expect(purityViolations('lib/src/core/session/x.dart', fixture('dovo_data_history_internals_import')), hasLength(1));
    });
    test("dovo_render's pure barrels are allowed, its Flutter contract is not", () {
      expect(purityViolations('lib/src/core/plan/x.dart', fixture('dovo_render_pure_import')), isEmpty);
      expect(purityViolations('lib/src/core/plan/x.dart', fixture('dovo_render_contract_import')), hasLength(1));
    });
    test('dart:io outside store', () => expect(purityViolations('lib/src/core/plan/x.dart', fixture('dart_io_import')), hasLength(1)));
    test('dart:isolate export outside store', () => expect(purityViolations('lib/src/core/eval/x.dart', fixture('dart_isolate_export')), hasLength(1)));
    test('dart:io inside store is allowed', () => expect(purityViolations('lib/src/core/store/x.dart', fixture('dart_io_import')), isEmpty));
    test('dart:io in the store barrel is allowed', () => expect(purityViolations('lib/core/store.dart', fixture('dart_io_import')), isEmpty));
    test('clean file passes (self import allowed)', () => expect(purityViolations('lib/src/core/model/x.dart', fixture('clean')), isEmpty));
  });

  group('folder contract (CORE-01)', () {
    test('analysis is strict', () {
      final options = File('analysis_options.yaml').readAsStringSync();
      for (final flag in ['strict-casts', 'strict-inference', 'strict-raw-types']) {
        expect(options, matches(RegExp('$flag:\\s*true')));
      }
    });

    test('lib/core/ holds the core barrels and nothing else', () {
      final barrels = Directory('lib/core').listSync().whereType<File>().map((f) => f.uri.pathSegments.last).toSet();
      // `testing.dart` is the CORE-25 in-memory fake barrel (ARCH §4.6 `FakeProjectRepository`);
      // `render_cache.dart` is the CORE-37 render-preview cache barrel (ARCH §4.3, D-45).
      expect(barrels, {'model.dart', 'ops.dart', 'eval.dart', 'formats.dart', 'plan.dart', 'codec.dart', 'store.dart', 'testing.dart', 'render_cache.dart'});
    });

    test('every file under lib/src/core is reachable from a core barrel (export or part)', () {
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
        walk('lib/core/$b.dart');
      }
      final all = _dartFiles('lib/src/core').map(_rel).toSet();
      expect(all.difference(exported), isEmpty, reason: 'files not reachable from a barrel');
      expect(exported.difference(all), isEmpty, reason: 'barrels export missing files');
    });

    test('every core lib file carries an OWNER header (D-33)', () {
      final missing = [
        for (final dir in _coreDirs)
          for (final f in _dartFiles(dir))
            if (!f.readAsStringSync().startsWith('// OWNER: ')) _rel(f),
      ];
      expect(missing, isEmpty);
    });
  });
}
