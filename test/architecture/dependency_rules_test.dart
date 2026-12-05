// OWNER: INT-01
// EXTENDED: AIS-01 (1.2.0 rules 9–12, 14 and 15 of AI_STUDIO_PLAN §3.1 / ARCH v1.2 §4.2)
// EXTENDED: INT-101 (1.2.0 rules 20–31 of ARCH v1.2 §4.2 and the V2-04 flag rule F)
//
// Architecture rules for the editor packages (ARCH §4.2 rules 1–7) and the owner's "no Material
// chrome" rule (ARCH §1.3) for the dovo_features files that editor tickets touch.
//
// 1.2.0 (AIS-01): the AI rules 9–12 (per package) and 14–15 (over every AI package) of
// AI_STUDIO_PLAN §3.1, in their ARCH v1.2 §4.2 wording (which wins). Rule 13's consent call sites
// are checked by packages/dovo_video/test/architecture/ai_call_sites_test.dart (rule 17 paths,
// V2-20). AIS-43 adds rule 17; INT-101 rules 16, 18–31.
//
// 1.2.0 (INT-101): rules 20, 22–24 and 29 per package (library purity, documents, features, search,
// editor ports), and repo-wide greps for rule 21 (plugins standalone, no sockets in Dart, Swift or
// Kotlin), 25 (pure photo and beauty core), 26 (library writes, App Group, create-new save-out), 27
// (read-only source opens, PDF tools write new files only), 28 (OpenNetworkConsent call site), 30
// (no content in logs), 31 (Material ban on the 1.2.0 UI files) and F (V2-04: the 1.2.0 flags are
// read only in each package's flags file). Their fixtures are under `fixtures/v12/`.
// INT-101 also adds the AIS rules 16 (dovo_ai purity; skipped until the package exists), 18 (no
// sockets in diarization, media analysis and search) and 19 (Genkit only in dovo_ai_genkit,
// through the injected transport) ahead of AIS-43, for the S1 exit criterion (FIX-S1Q-2).
//
// * Every `packages/*/pubspec.yaml` is parsed (dependencies, dev_dependencies,
//   dependency_overrides) and every Dart file of the package (excluding build output, hidden
//   directories and nested packages such as `example/`) is scanned for `import`/`export` URIs.
// * A rule whose package does not exist yet is skipped with a notice. Rule 8 (`UserConsent.accepted(`) belongs to UX-01's own architecture test.
// * The Material scan matches the ARCH §1.3 names as whole identifiers in code only (comments and
//   string literals are ignored), so `DovoTextField`, `DovoIconButton` and other kit wrappers
//   pass. The baseline is empty: these files have zero matches.
// * Every rule is proven to fire by a negative fixture in `test/architecture/fixtures/`. Fixture
//   trees mirror the repo layout with a `.fixture` suffix on every file, so neither the analyzer
//   nor pub treat them as real packages or sources.
//
// ENGINE_TODO §7.2 (one package per part of the app): rule H keeps dovo_photo on the shared packages
// and the engine side, and rule X keeps the media packages (video, photo, documents) apart: a media
// package never uses another medium's package, and only the app shell (dovo_features and the app
// root) uses a media package. Cross-media actions are ports the app root fills. Rule S keeps the app
// shell on top: only the app root uses dovo_features, so no media package (nor any other) sits
// above a package that sits above it.
//
// No dependency beyond `flutter_test` and `dart:io`: the root pubspec is an integration file, so the
// pubspec reader below handles the block-style YAML subset pub manifests use.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final root = _findRepoRoot();
  final repo = RepoTree(root);

  group('ARCH §4.2 dependency rules hold on this tree', () {
    for (final rule in [...repoRules, ...v12RepoRules]) {
      final present = rule.packages.any(repo.hasPackage);
      test(
        'rule ${rule.id}: ${rule.summary}',
        () {
          final violations = rule.check(repo);
          expect(violations, isEmpty, reason: _describe(violations));
        },
        skip: present ? false : 'none of ${rule.packages.join(', ')} exists yet; rule ${rule.id} skipped',
      );
    }
    for (final rule in [...dependencyRules, ...v12DependencyRules]) {
      final present = repo.hasPackage(rule.package);
      test(
        'rule ${rule.id}: ${rule.summary}',
        () {
          final violations = rule.check(repo);
          expect(violations, isEmpty, reason: _describe(violations));
        },
        skip: present ? false : 'packages/${rule.package} does not exist yet; rule ${rule.id} skipped',
      );
    }
  });

  group('ARCH §1.3 forbidden Material names in editor-touched dovo_features files', () {
    test('every listed file that exists has zero matches (empty baseline)', () {
      final violations = materialRule.check(repo);
      expect(violations, isEmpty, reason: _describe(violations));
    });

    test('the scanned list covers the UX-02, UX-03, UX-04, UX-41 and UX-42 owns lists', () {
      expect(editorTouchedFeatureFiles, hasLength(12));
      expect(editorTouchedFeatureFiles.toSet(), hasLength(12));
      for (final path in editorTouchedFeatureFiles) {
        expect(path, startsWith('packages/dovo_features/lib/'));
        expect(path, endsWith('.dart'));
      }
    });

    test('the scanned list equals every dovo_features Dart file owned in BUILD_PLAN §6 that exists', () {
      final plan = repo.readFile('docs/v1.1/editor/BUILD_PLAN.md');
      // The planning docs are not part of a release checkout.
      if (plan == null) return;
      final owned = featureFilesOwnedInPlan(plan);
      expect(owned.keys.where((path) => repo.readFile(path) != null).toSet(), editorTouchedFeatureFiles.toSet());
      expect(owned.values.toSet(), <String>{'UX-02', 'UX-03', 'UX-04', 'UX-41', 'UX-42'});
    });
  });

  group('negative fixtures make each rule fire', () {
    final fixturesDir = Directory('${root.path}/test/architecture/fixtures');
    final onDisk = fixturesDir.existsSync()
        ? (fixturesDir.listSync().whereType<Directory>().map((d) => _baseName(d.path)).where((n) => n != 'v12').toList()..sort())
        : <String>[];
    final v12Dir = Directory('${fixturesDir.path}/v12');
    final v12OnDisk = v12Dir.existsSync()
        ? (v12Dir.listSync().whereType<Directory>().map((d) => _baseName(d.path)).toList()..sort())
        : <String>[];

    test('every fixture directory has an expectation and every expectation a directory', () {
      expect(onDisk.toSet(), fixtureExpectations.keys.toSet());
    });

    test('every rule (1–12, 14, 15, A, D, H, L, X, S and M) has at least one negative fixture', () {
      final covered = fixtureExpectations.values.expand((ids) => ids).toSet();
      expect(covered, containsAll(<String>[...dependencyRules.map((r) => r.id), ...repoRules.map((r) => r.id), materialRule.id]));
    });

    test('every v12 fixture directory has an expectation and every expectation a directory', () {
      expect(v12OnDisk.toSet(), v12FixtureExpectations.keys.toSet());
      expect(v12FixtureExpectations.keys, containsAll(v12FixtureViolationCounts.keys));
    });

    test('every 1.2.0 rule (16, 18, 19, 20–31 and F) has a negative fixture that fires it alone or with its overlap', () {
      final ids = <String>[...v12DependencyRules.map((r) => r.id), ...v12RepoRules.map((r) => r.id)];
      expect(ids.toSet(), {'16', '18', '19', for (var i = 20; i <= 31; i++) '$i', 'F'});
      final covered = v12FixtureExpectations.values.expand((fired) => fired).toSet();
      expect(covered, containsAll(ids));
      for (final id in ids) {
        expect(v12FixtureExpectations.entries.where((e) => e.value.contains(id) && v12FixtureViolationCounts.containsKey(e.key)),
            isNotEmpty, reason: 'rule $id has no counted fixture');
      }
    });

    test('the 1.2.0 rules are ARCH v1.2 §4.2 rules 16, 18, 19, 20–31 and V2-04', () {
      final arch = repo.readFile('docs/v1.2/ARCHITECTURE.md');
      // The planning docs are not part of a release checkout.
      if (arch == null) return;
      for (final id in [16, 18, 19, for (var i = 20; i <= 31; i++) i]) {
        expect(arch, contains('\n$id. '), reason: 'ARCH v1.2 §4.2 has no rule $id');
      }
      expect(arch, contains('**V2-04**'));
      expect(arch, contains('lib/src/{store,import,inbox,actions,db,desktop}/'), reason: 'rule 20 records the desktop/ allowance');
    });

    for (final entry in v12FixtureExpectations.entries) {
      test('v12/${entry.key} fires exactly ${entry.value.isEmpty ? 'nothing' : entry.value.join(', ')}', () {
        final fixture = RepoTree(Directory('${fixturesDir.path}/v12/${entry.key}'), suffix: '.fixture');
        final violations = checkAll(fixture);
        final fired = violations.map((v) => v.rule).toSet();
        expect(fired, entry.value, reason: _describe(violations));
        if (entry.value.isNotEmpty) expect(violations, isNotEmpty);
        final count = v12FixtureViolationCounts[entry.key];
        if (count != null) expect(violations, hasLength(count), reason: _describe(violations));
      });
    }

    test('the AI rules are ARCH v1.2 §4.2 rules 9–12, 14 and 15', () {
      expect(<String>[...dependencyRules.map((r) => r.id), ...repoRules.map((r) => r.id)],
          containsAll(<String>['9', '10', '11', '12', '14', '15']));
      final arch = repo.readFile('docs/v1.2/ARCHITECTURE.md');
      // The planning docs are not part of a release checkout.
      if (arch == null) return;
      for (final id in ['9', '10', '11', '12', '14', '15']) {
        expect(arch, contains('\n$id. '), reason: 'ARCH v1.2 §4.2 has no rule $id');
      }
    });

    for (final entry in fixtureExpectations.entries) {
      test('${entry.key} fires exactly ${entry.value.isEmpty ? 'nothing' : entry.value.join(', ')}', () {
        final fixture = RepoTree(Directory('${fixturesDir.path}/${entry.key}'), suffix: '.fixture');
        final violations = checkAll(fixture);
        final fired = violations.map((v) => v.rule).toSet();
        expect(fired, entry.value, reason: _describe(violations));
        if (entry.value.isNotEmpty) expect(violations, isNotEmpty);
        final count = fixtureViolationCounts[entry.key];
        if (count != null) expect(violations, hasLength(count), reason: _describe(violations));
      });
    }

    test('every counted fixture exists', () {
      expect(fixtureExpectations.keys, containsAll(fixtureViolationCounts.keys));
    });
  });

  group('Dart source reader', () {
    test('blanks comments and, on request, string contents, preserving offsets', () {
      const src = "a /* x /* nested */ y */ b // c\n'Slider \${Card()} \$x' r'\\' \"\"\"Chip\n\"\"\" d";
      final code = blankNonCode(src, blankStrings: true);
      expect(code.length, src.length);
      expect(code.split('\n').length, src.split('\n').length);
      expect(identifiersIn(code), containsAll(<String>['a', 'b', 'Card', 'd']));
      expect(identifiersIn(code), isNot(contains('Slider')));
      expect(identifiersIn(code), isNot(contains('Chip')));
      expect(identifiersIn(code), isNot(contains('nested')));
      expect(identifiersIn(code), isNot(contains('c')));
    });

    test('reads import/export URIs from the directive header only', () {
      const src = '''
#!/usr/bin/env dart
// import 'package:commented/out.dart';
@TestOn('vm')
library;

import 'package:a/a.dart' as a show A;
import 'package:b/b.dart'
    if (dart.library.io) 'package:b_io/b.dart'
    if (dart.library.js_interop) 'package:b_web/b.dart';
export "package:c/c.dart" hide C;
part 'part.dart';

void main() { const s = 'package:not_a_directive/x.dart'; }
import 'package:after_code/x.dart';
''';
      expect(directiveUris(src), <String>[
        'package:a/a.dart',
        'package:b/b.dart',
        'package:b_io/b.dart',
        'package:b_web/b.dart',
        'package:c/c.dart',
      ]);
    });

    test('parses block-style pubspec dependency sections', () {
      const yaml = '''
name: demo # trailing comment
environment:
  sdk: ^3.5.0
dependencies:
  flutter:
    sdk: flutter
  meta: ^1.11.0
  # commented: ^1.0.0
  "quoted_pkg": any
  dovo_video:
    path: ../dovo_video
dev_dependencies:
  test: ^1.25.0
dependency_overrides: {}
flutter:
  uses-material-design: true
''';
      final pubspec = Pubspec.parse(yaml);
      expect(pubspec.name, 'demo');
      expect(pubspec.dependencies, <String>{'flutter', 'meta', 'quoted_pkg', 'dovo_video'});
      expect(pubspec.devDependencies, <String>{'test'});
      expect(pubspec.overrides, isEmpty);
    });
  });
}

// ---------------------------------------------------------------------------------------------
// Rules
// ---------------------------------------------------------------------------------------------

/// Every package of the editor release (ARCH §4.1). dovo_features may depend on none of them.
const editorPackages = <String>{
  'dovo_video',
  'dovo_editor_core',
  'dovo_render',
  'dovo_transcription',
  'dovo_whisper',
};

/// The dovo_features files an editor ticket owns (BUILD_PLAN §6 owns lists of UX-02, UX-03,
/// UX-04, UX-41 and UX-42) that still exist: the `chrome.dart` and `storage.dart` entry points went
/// when their contents moved down to the shared packages (ENGINE_TODO §7.2, rule S), and
/// `licenses.dart` is `licences.dart` now.
const editorTouchedFeatureFiles = <String>[
  // UX-02 (its orientation policy has since moved down to dovo_platform)
  'packages/dovo_features/lib/src/player/dovo_player_actions.dart',
  // UX-03
  'packages/dovo_features/lib/src/library/dovo_home_screen.dart',
  // UX-04
  'packages/dovo_features/lib/src/more/tools/storage_usage.dart',
  'packages/dovo_features/lib/src/more/tools/dovo_storage_screen.dart',
  'packages/dovo_features/lib/src/more/settings/dovo_settings_screen.dart',
  // UX-41
  'packages/dovo_features/lib/src/player/dovo_controls_overlay.dart',
  'packages/dovo_features/lib/src/player/dovo_player_screen.dart',
  'packages/dovo_features/lib/src/controllers/player_controller.dart',
  'packages/dovo_features/lib/src/player/options/dovo_player_options_panel.dart',
  // UX-42
  'packages/dovo_features/lib/src/more/about/legal_texts.dart',
  'packages/dovo_features/lib/src/more/about/dovo_licences_screen.dart',
  'packages/dovo_features/lib/src/more/about/dovo_about_screen.dart',
];

/// ARCH §1.3 rule 1: Material chrome that editor surfaces must not use (whole identifiers).
const forbiddenMaterialNames = <String>[
  'AlertDialog', 'Slider', 'RangeSlider', 'ListTile', 'ExpansionTile', 'showDatePicker', //
  'LinearProgressIndicator', 'CircularProgressIndicator', 'Switch', 'Checkbox', 'PopupMenuButton',
  'showMenu', 'MenuAnchor', 'DropdownButton', 'DropdownMenu', 'showModalBottomSheet', 'showDialog',
  'Dialog', 'SimpleDialog', 'SnackBar', 'LicensePage', 'TextField', 'TextFormField',
  'ElevatedButton', 'TextButton', 'OutlinedButton', 'FilledButton', 'IconButton',
  'FloatingActionButton', 'Chip', 'ChoiceChip', 'FilterChip', 'TabBar', 'ReorderableListView',
  'Card',
];

/// One entry per directory in `test/architecture/fixtures/` (see its README.md) and the exact set
/// of rule ids the fixture must fire. Empty sets are positive controls: look-alikes that must pass.
const fixtureExpectations = <String, Set<String>>{
  'ok_wrappers_and_barrels': <String>{},
  'm_unlisted_file_not_scanned': <String>{},
  'r1_features_depends_on_editor': {'1'},
  'r1_features_dev_dependency_and_override': {'1'},
  'r1_features_imports_editor': {'1'},
  'r2_core_imports_flutter': {'2'},
  'r2_core_imports_dovo_package': {'2'},
  'r2_core_dart_io_outside_store': {'2'},
  'r2_core_imports_dart_ui_and_third_party': {'2'},
  'r2_core_imports_history_internals': {'2'},
  'r2_core_imports_render_contract': {'2'},
  'r3_render_extra_dependency': {'3'},
  'r3_render_depends_on_core_and_plugin': {'3'},
  'r3_render_platform_channel': {'3'},
  'r4_contract_imports_bridge': {'4'},
  'r4_package_imports_bridge': {'4'},
  'r5_whisper_imports_dovo': {'5'},
  'r6_transcription_widget_code': {'6'},
  'r6_transcription_widget_class_without_import': {'6'},
  'r7_editor_imports_bridge': {'7'},
  'm_features_material_chrome': {'M'},
  'm_features_material_in_interpolation': {'M'},
  // 1.2.0 (AIS-01).
  'ok_ai_packages_clean': <String>{},
  'rA_ai_depends_on_engine_editor_and_keys': {'A'},
  'rB_data_depends_on_ui_and_impure_folders': {'B', 'S'},
  'rB_history_folder_imports_flutter_and_data': {'B'},
  'r9_providers_imports_flutter_and_dovo': {'9'},
  'r10_studio_widget_code': {'10'},
  'r11_secure_keys_depends_on_dovo': {'11'},
  'r11_features_imports_secure_keys': {'11'},
  'r12_editor_imports_native_plugins': {'12'},
  'rP_documents_depends_on_features_and_editor': {'P', 'S'},
  'r14_http_client_outside_transport': {'14'},
  'r15_key_in_url': {'15'},
  'r15_logs_content': {'15'},
  // EXTENDED: LNK-02 (the link-download plugin, rule D).
  'rD_downloads_depends_on_dovo': {'D'},
  'rD_features_imports_downloads': {'D'},
  'rD_downloads_logs_link': {'D'},
  // The Files & Media Home package's manifest (rule L).
  'rL_library_depends_on_network_and_ui': {'L', 'S'},
  // The photo package (rule H) and the media packages kept apart (rule X; ENGINE_TODO §7.2).
  'rH_photo_depends_on_features_and_ai': {'H', 'X', 'S'},
  'rX_media_packages_use_each_other': {'X'},
  // Only the app root uses the app shell (rule S; ENGINE_TODO §7.2).
  'rS_video_imports_features_internals': {'S'},
  'rS_video_imports_features_barrel': {'S'},
  'rS_media_packages_use_app_shell': {'S'},
};

/// Exact violation counts for fixtures where the count itself proves something (every offending
/// line or manifest entry is reported, not just the first one).
const fixtureViolationCounts = <String, int>{
  'r1_features_dev_dependency_and_override': 2,
  'r2_core_imports_flutter': 3,
  'r2_core_dart_io_outside_store': 1,
  'r2_core_imports_dart_ui_and_third_party': 2,
  'r2_core_imports_history_internals': 2,
  'r2_core_imports_render_contract': 1,
  'r3_render_extra_dependency': 3,
  'r3_render_platform_channel': 4,
  'r4_contract_imports_bridge': 2,
  'r7_editor_imports_bridge': 2,
  'm_features_material_chrome': 5,
  'rA_ai_depends_on_engine_editor_and_keys': 5,
  'rB_data_depends_on_ui_and_impure_folders': 7,
  'rB_history_folder_imports_flutter_and_data': 3,
  'r9_providers_imports_flutter_and_dovo': 3,
  'r10_studio_widget_code': 2,
  'r11_secure_keys_depends_on_dovo': 2,
  'r11_features_imports_secure_keys': 2,
  'r12_editor_imports_native_plugins': 3,
  'rP_documents_depends_on_features_and_editor': 5,
  'r14_http_client_outside_transport': 3,
  'r15_key_in_url': 2,
  'r15_logs_content': 4,
  'rD_downloads_depends_on_dovo': 2,
  'rD_features_imports_downloads': 2,
  'rD_downloads_logs_link': 2,
  'rL_library_depends_on_network_and_ui': 4,
  'rH_photo_depends_on_features_and_ai': 9,
  'rX_media_packages_use_each_other': 4,
  'rS_video_imports_features_internals': 3,
  'rS_video_imports_features_barrel': 2,
  'rS_media_packages_use_app_shell': 4,
};

/// One rule violation: which rule, where, and what.
class Violation {
  const Violation(this.rule, this.location, this.message);

  final String rule;
  final String location;
  final String message;

  @override
  String toString() => 'rule $rule: $location: $message';
}

/// A dependency rule bound to the package it constrains.
class DependencyRule {
  const DependencyRule(this.id, this.package, this.summary, this._check);

  final String id;
  final String package;
  final String summary;
  final void Function(RepoTree repo, PackageView pkg, void Function(String location, String message) report)
      _check;

  List<Violation> check(RepoTree repo) {
    final pkg = repo.package(package);
    if (pkg == null) return const [];
    final out = <Violation>[];
    _check(repo, pkg, (location, message) => out.add(Violation(id, location, message)));
    return out;
  }
}

/// The Material scan, as a rule with id `M`.
class MaterialRule {
  const MaterialRule();

  String get id => 'M';

  List<Violation> check(RepoTree repo) {
    final pattern = RegExp('(?<![A-Za-z0-9_\$])(${forbiddenMaterialNames.join('|')})(?![A-Za-z0-9_\$])');
    final out = <Violation>[];
    for (final path in editorTouchedFeatureFiles) {
      final source = repo.readFile(path);
      if (source == null) continue;
      final code = blankNonCode(source, blankStrings: true);
      for (final m in pattern.allMatches(code)) {
        final line = '\n'.allMatches(code.substring(0, m.start)).length + 1;
        out.add(Violation(id, '$path:$line', 'Material chrome `${m[1]}` (ARCH §1.3); use the Dovo kit component'));
      }
    }
    return out;
  }
}

const materialRule = MaterialRule();

/// ARCH §4.2 rules 1–7.
final dependencyRules = <DependencyRule>[
  DependencyRule('1', 'dovo_features', 'dovo_features depends on no editor package', (repo, pkg, report) {
    _forbidPackages(pkg, editorPackages, report, why: 'dovo_features must not depend on editor packages');
  }),
  DependencyRule(
    '2',
    'dovo_editor_core',
    "the dovo_video core (lib/src/core/, lib/core/, test/core/, tool/core/) is pure Dart (meta, collection, crypto, path, characters, dovo_data's history and files barrels, dovo_render's pure barrels; dart:io/isolate only in lib/src/core/store/)",
    (repo, pkg, report) {
      const allowed = {'meta', 'collection', 'crypto', 'path', 'characters'};
      for (final dep in pkg.pubspec.dependencies) {
        if (!allowed.contains(dep) && dep != 'dovo_data' && dep != 'dovo_render') {
          report(pkg.pubspecPath, 'dependency `$dep` is not one of ${allowed.join(', ')}');
        }
      }
      for (final dep in {...pkg.pubspec.devDependencies, ...pkg.pubspec.overrides}) {
        if (dep == 'flutter' || dep == 'flutter_test' || (dep.startsWith('dovo_') && dep != pkg.name)) {
          report(pkg.pubspecPath, 'dev dependency `$dep` is not allowed in the pure core package');
        }
      }
      for (final file in pkg.dartFiles) {
        final inLib = file.packagePath.startsWith('lib/');
        final inStore = file.packagePath.startsWith('lib/src/core/store/');
        for (final uri in file.uris) {
          final p = packageOf(uri);
          if (uri == 'dart:ui' || p == 'flutter' || p == 'flutter_test' || p == 'sky_engine') {
            report(file.repoPath, 'imports `$uri`: no Flutter in the dovo_video core');
          } else if (p == 'dovo_history' || p == 'dovo_files') {
            if (uri != historyBarrel && uri != filesBarrel) report(file.repoPath, 'imports `$uri`: use $historyBarrel or $filesBarrel');
          } else if (p == 'dovo_render') {
            if (!renderPureBarrels.contains(uri)) report(file.repoPath, 'imports `$uri`: use ${renderPureBarrels.join(', ')}');
          } else if (p != null && p.startsWith('dovo_') && p != pkg.name) {
            report(file.repoPath, 'imports `$uri`: no dovo_* package (nor the editor or captions of dovo_video) in the core');
          } else if (inLib && p != null && p != pkg.name && !allowed.contains(p)) {
            report(file.repoPath, 'imports `$uri`: lib/ may import only ${allowed.join(', ')}');
          } else if (inLib && !inStore && (uri == 'dart:io' || uri == 'dart:isolate')) {
            report(file.repoPath, 'imports `$uri` outside lib/src/core/store/');
          }
        }
      }
    },
  ),
  DependencyRule(
    '3',
    'dovo_render',
    "dovo_render depends only on flutter, characters, collection, crypto, meta and dovo_data's files barrel; no platform channels outside lib/src/bridge/",
    (repo, pkg, report) {
      const allowed = {'flutter', 'characters', 'collection', 'crypto', 'meta', 'dovo_data', 'dovo_files'};
      for (final dep in pkg.pubspec.dependencies) {
        if (!allowed.contains(dep)) report(pkg.pubspecPath, 'dependency `$dep` is not one of ${allowed.join(', ')}');
      }
      // Never the core, the engine, a media package, the app shell or the AI packages, in any file.
      _forbidPackages(
        pkg,
        null,
        report,
        allowDovo: const {'dovo_data', 'dovo_files'},
        why: 'dovo_render sits below the editors, engines and media packages',
      );
      for (final file in pkg.dartFiles) {
        final inLib = file.packagePath.startsWith('lib/');
        for (final uri in file.uris) {
          final p = packageOf(uri);
          if (inLib && p != null && p != pkg.name && !allowed.contains(p) && !p.startsWith('dovo_')) {
            report(file.repoPath, 'imports `$uri`: lib/ may import only ${allowed.join(', ')}');
          } else if (p == 'dovo_files' && uri != filesBarrel) {
            report(file.repoPath, 'imports `$uri`: use $filesBarrel');
          }
        }
        if (inLib && !file.packagePath.startsWith('lib/src/bridge/')) {
          final code = blankNonCode(file.source, blankStrings: true);
          for (final m in _platformChannel.allMatches(code)) {
            report('${file.repoPath}:${_lineAt(code, m.start)}',
                'uses `${m[0]}`: the reference renderer and the contract talk to no platform; a bridge goes in lib/src/bridge/');
          }
          if (file.uris.contains('dart:ffi')) report(file.repoPath, 'imports `dart:ffi` outside lib/src/bridge/');
        }
      }
    },
  ),
  DependencyRule(
    '4',
    'dovo_render',
    "dovo_render's bridge (bridge.dart, lib/src/bridge/) is the plugin's Dart side: the contract and the pure barrels never import it, and no other package does (only the app root constructs the engine)",
    (repo, pkg, report) {
      for (final file in pkg.dartFiles.where((f) => f.packagePath.startsWith('lib/') && !_inRenderBridge(f.packagePath))) {
        for (final uri in file.uris) {
          if (_isRenderBridgeUri(uri, file.packagePath)) {
            report(file.repoPath, 'imports `$uri`: the render contract and the pure barrels never reach the plugin bridge');
          }
        }
      }
      // dovo_video is rule 7's.
      for (final name in repo.packageNames) {
        if (name == pkg.name || name == 'dovo_video') continue;
        for (final file in repo.package(name)!.dartFiles) {
          for (final uri in file.uris) {
            if (_isRenderBridgeUri(uri, null)) report(file.repoPath, 'imports `$uri`: only the app root constructs the engine');
          }
        }
      }
    },
  ),
  DependencyRule(
    'A',
    'dovo_ai',
    'dovo_ai depends only on what its folders may use (no engine, editor UI, features or key store)',
    (repo, pkg, report) {
      const allowed = {
        'flutter',
        'characters',
        'collection',
        'crypto',
        'ffi',
        'meta',
        'path',
        'dovo_data',
        'dovo_render',
      };
      for (final dep in {...pkg.pubspec.dependencies, ...pkg.pubspec.overrides}) {
        if (!allowed.contains(dep)) report(pkg.pubspecPath, 'dependency `$dep` is not one of ${allowed.join(', ')}');
      }
      for (final dep in pkg.pubspec.devDependencies) {
        if (dep.startsWith('dovo_') && !allowed.contains(dep)) report(pkg.pubspecPath, 'dev dependency `$dep` is not allowed');
      }
      for (final file in pkg.dartFiles) {
        for (final uri in file.uris) {
          if (packageOf(uri) == 'dovo_render' && !renderPureBarrels.contains(uri)) {
            report(file.repoPath, 'imports `$uri`: AI code uses only ${renderPureBarrels.join(', ')}');
          }
        }
      }
    },
  ),
  DependencyRule(
    'B',
    'dovo_data',
    'dovo_data depends only on what its folders may use; its domain, sqlite, history, files and download folders stay pure Dart (no Flutter, no other folder)',
    (repo, pkg, report) {
      const allowed = {'flutter', 'crypto', 'meta', 'path', 'path_provider', 'shared_preferences'};
      for (final dep in {...pkg.pubspec.dependencies, ...pkg.pubspec.overrides}) {
        if (!allowed.contains(dep)) report(pkg.pubspecPath, 'dependency `$dep` is not one of ${allowed.join(', ')}');
      }
      for (final dep in pkg.pubspec.devDependencies) {
        if (dep.startsWith('dovo_')) report(pkg.pubspecPath, 'dev dependency `$dep` is not allowed');
      }
      // The pure packages dovo_library and dovo_search (rules 20 and 24) use the domain and sqlite
      // folders; the editor core and the PDF markup (rules 2, 22) use the history folder.
      for (final (folder, folderAllowed) in const [
        ('dovo_domain', {'meta'}),
        ('dovo_sqlite', <String>{}),
        ('dovo_history', {'meta'}),
        ('dovo_files', {'meta', 'path'}),
        ('dovo_download', {'meta', 'crypto'}),
      ]) {
        final view = repo.package(folder);
        if (view == null) continue;
        _onlyAllowed(view, folderAllowed, report, 'rule B');
        _pureDevDependencies(view, const {}, report, 'rule B');
      }
    },
  ),
  DependencyRule('5', 'dovo_whisper', 'dovo_whisper depends on no dovo_* package', (repo, pkg, report) {
    _forbidPackages(pkg, null, report, allowDovo: const {}, why: 'dovo_whisper is standalone');
  }),
  DependencyRule(
    '6',
    'dovo_transcription',
    "dovo_transcription never depends on the engine, the video editor or its core, or dovo_features (dovo_render only through its pure barrels); no widget code",
    (repo, pkg, report) {
      const forbidden = {'dovo_video', 'dovo_editor_core', 'dovo_features'};
      _forbidPackages(pkg, forbidden, report, why: 'transcription is independent of the engine and the UI');
      for (final file in pkg.dartFiles) {
        for (final uri in file.uris) {
          if (packageOf(uri) == 'dovo_render' && !renderPureBarrels.contains(uri)) {
            report(file.repoPath, 'imports `$uri`: transcription uses only ${renderPureBarrels.join(', ')}');
          }
        }
      }
      _forbidWidgetCode(pkg, report);
    },
  ),
  // The app shell (dovo_features) is rule S's: no package below the root uses it.
  DependencyRule(
    '7',
    'dovo_video',
    "dovo_video never uses the plugin side of dovo_render (bridge.dart, lib/src/bridge/)",
    (repo, pkg, report) {
      for (final file in pkg.dartFiles) {
        for (final uri in file.uris) {
          if (_isRenderBridgeUri(uri, null)) {
            report(file.repoPath, 'imports `$uri`: dovo_video talks to the engine through the render contract only');
          }
        }
      }
    },
  ),
  // 1.2.0 (AIS-01; AI_STUDIO_PLAN §3.1, ARCH v1.2 §4.2).
  DependencyRule(
    '9',
    'dovo_ai_providers',
    'dovo_ai_providers depends only on meta, collection, crypto and the SDK (no Flutter, no dovo_*)',
    (repo, pkg, report) {
      const allowed = {'meta', 'collection', 'crypto'};
      for (final dep in pkg.pubspec.dependencies) {
        if (!allowed.contains(dep)) report(pkg.pubspecPath, 'dependency `$dep` is not one of ${allowed.join(', ')}');
      }
      for (final dep in {...pkg.pubspec.devDependencies, ...pkg.pubspec.overrides}) {
        if (dep == 'flutter' || dep == 'flutter_test' || (dep.startsWith('dovo_') && dep != pkg.name)) {
          report(pkg.pubspecPath, 'dev dependency `$dep` is not allowed in dovo_ai_providers');
        }
      }
      for (final file in pkg.dartFiles) {
        final shipped = file.packagePath.startsWith('lib/') || file.packagePath.startsWith('tool/');
        for (final uri in file.uris) {
          final p = packageOf(uri);
          if (uri == 'dart:ui' || p == 'flutter' || p == 'flutter_test' || p == 'sky_engine') {
            report(file.repoPath, 'imports `$uri`: no Flutter in dovo_ai_providers');
          } else if (p != null && p.startsWith('dovo_') && p != pkg.name) {
            report(file.repoPath, 'imports `$uri`: no dovo_* package in dovo_ai_providers');
          } else if (shipped && p != null && p != pkg.name && !allowed.contains(p)) {
            report(file.repoPath, 'imports `$uri`: lib/ and tool/ may import only ${allowed.join(', ')} and the SDK');
          }
        }
      }
    },
  ),
  DependencyRule(
    '10',
    'dovo_ai_studio',
    'dovo_ai_studio depends on the AI layer, transcription, characters, collection, meta, path only; no widgets',
    (repo, pkg, report) {
      const allowed = {
        'flutter', // only because dovo_transcription needs it; no widget code (below)
        'characters',
        'collection',
        'meta',
        'path',
        'dovo_ai_core',
        'dovo_ai_providers',
        'dovo_transcription',
      };
      const forbidden = {
        'dovo_render',
        'dovo_video',
        'dovo_editor_core',
        'dovo_features',
        'dovo_secure_keys',
      };
      for (final dep in pkg.pubspec.dependencies) {
        if (!forbidden.contains(dep) && !allowed.contains(dep)) {
          report(pkg.pubspecPath, 'dependency `$dep` is not one of ${allowed.join(', ')}');
        }
      }
      _forbidPackages(pkg, forbidden, report, why: 'AI Studio never reaches the engine, the editor UI, features or the key store');
      for (final file in pkg.dartFiles.where((f) => f.packagePath.startsWith('lib/'))) {
        for (final uri in file.uris) {
          final p = packageOf(uri);
          if (p != null && p != pkg.name && !allowed.contains(p) && !forbidden.contains(p)) {
            report(file.repoPath, 'imports `$uri`: lib/ may import only ${allowed.join(', ')}');
          }
        }
      }
      _forbidWidgetCode(pkg, report);
    },
  ),
  DependencyRule(
    '11',
    'dovo_secure_keys',
    'dovo_secure_keys depends on no dovo_* package and only the app root imports it',
    (repo, pkg, report) {
      _forbidPackages(pkg, null, report, allowDovo: const {}, why: 'the key store plugin is standalone');
      for (final name in repo.packageNames) {
        if (name == pkg.name) continue;
        final other = repo.package(name)!;
        _forbidPackages(other, {pkg.name}, report, why: 'only the app root imports dovo_secure_keys');
      }
    },
  ),
  DependencyRule(
    '12',
    'dovo_video',
    'dovo_video never depends on the key store or the 1.2.0 native plugins (AI packages as types only)',
    (repo, pkg, report) {
      _forbidPackages(
        pkg,
        const {
          'dovo_secure_keys',
          'dovo_face_tracking',
          'dovo_diarization',
          'dovo_media_analysis',
          'dovo_pdf',
          'dovo_library_native',
        },
        report,
        why: 'dovo_video reaches native plugins only through ports adapted at the app root',
      );
    },
  ),
  // dovo_documents holds the viewers (rules 22, 31) and the PDF plugin (rules 21, 27) as folders;
  // this rule checks the merged manifest.
  DependencyRule(
    'P',
    'dovo_documents',
    'dovo_documents depends only on what its folders may use (no features, editor, AI or search)',
    (repo, pkg, report) {
      const allowed = {
        'flutter',
        'material_ui',
        'characters',
        'flutter_riverpod',
        'dovo_ui_kit',
        'dovo_data',
        'dovo_library',
        'dovo_library_native',
      };
      for (final dep in {...pkg.pubspec.dependencies, ...pkg.pubspec.overrides}) {
        if (!allowed.contains(dep)) report(pkg.pubspecPath, 'dependency `$dep` is not one of ${allowed.join(', ')}');
      }
      for (final dep in pkg.pubspec.devDependencies) {
        if (dep.startsWith('dovo_') && !allowed.contains(dep)) report(pkg.pubspecPath, 'dev dependency `$dep` is not allowed');
      }
    },
  ),
  // EXTENDED: LNK-02 (docs/v1.2/player/LINK_VIDEOS.md): the link-download plugin is the one place
  // besides the AI transport and the speed test that opens connections (URLSession), so it stays
  // standalone, only the app root's wiring imports it, and it logs only literals (rule 30's
  // reach: never a link or a path).
  DependencyRule(
    'D',
    'dovo_downloads',
    'dovo_downloads depends on no dovo_* package, only the app root imports it, and it logs only literals',
    (repo, pkg, report) {
      _forbidPackages(pkg, null, report, allowDovo: const {}, why: 'the link-download plugin is standalone');
      for (final name in _unmergedPackageNames(repo)) {
        if (name == pkg.name) continue;
        final other = repo.package(name)!;
        _forbidPackages(other, {pkg.name}, report, why: 'only the app root (lib/wiring/) imports dovo_downloads');
      }
      for (final file in pkg.dartFiles.where((f) => f.packagePath.startsWith('lib/'))) {
        final code = blankNonCode(file.source, blankStrings: true);
        final withStrings = blankNonCode(file.source, blankStrings: false);
        for (final m in _logCall.allMatches(code)) {
          final close = _closingParen(code, m.end - 1);
          if (close < 0) continue;
          final raw = withStrings.substring(m.end, close).trim();
          final leftover = code.substring(m.end, close).replaceAll(RegExp(r'''\br(?=['"])|['"\s,]'''), '');
          if (leftover.isNotEmpty || RegExp(r'\$[A-Za-z_{]').hasMatch(raw)) {
            report('${file.repoPath}:${_lineAt(code, m.start)}', 'logs `${_short(raw)}`: dovo_downloads logs only string literals (rule D)');
          }
        }
      }
      for (final file in pkg.sourceFiles(nativeExtensions).where((f) => _shipped(f.packagePath))) {
        final code = blankNonCode(file.source, blankStrings: true);
        final withStrings = blankNonCode(file.source, blankStrings: false);
        for (final m in _nativeLogCall.allMatches(code)) {
          final close = _closingParen(code, m.end - 1);
          if (close < 0) continue;
          final raw = withStrings.substring(m.end, close).trim();
          final leftover = code.substring(m.end, close).replaceAll(RegExp(r'''['"\s,]'''), '');
          if (leftover.isNotEmpty || raw.contains(r'\(')) {
            report('${file.repoPath}:${_lineAt(code, m.start)}', 'logs `${_short(raw)}`: dovo_downloads logs only string literals (rule D)');
          }
        }
      }
    },
  ),
  // The Files & Media Home is one package (ENGINE_TODO §7.2); its folders keep rules 20, 21, 24
  // and D, and this rule checks the manifest they share.
  DependencyRule(
    'L',
    'dovo_library',
    'dovo_library depends only on what its folders may use (no network library, UI kit, features, editor or AI UI)',
    (repo, pkg, report) {
      const allowed = {
        'flutter',
        'characters',
        'collection',
        'crypto',
        'meta',
        'path',
        'dovo_data',
        'dovo_ai',
      };
      for (final dep in {...pkg.pubspec.dependencies, ...pkg.pubspec.overrides}) {
        if (!allowed.contains(dep)) report(pkg.pubspecPath, 'dependency `$dep` is not one of ${allowed.join(', ')}');
      }
      for (final dep in pkg.pubspec.devDependencies) {
        if (dep.startsWith('dovo_') && !allowed.contains(dep)) report(pkg.pubspecPath, 'dev dependency `$dep` is not allowed');
      }
    },
  ),
  // The photo package (ENGINE_TODO §7.2 step 5): the viewer, the editor and the tools, on the
  // shared packages and the engine side only. Its document folder (the `.dvphoto` file, history
  // and store) stays pure Dart, as it was in the core.
  DependencyRule(
    'H',
    'dovo_photo',
    'dovo_photo depends only on the shared packages and dovo_render (never the video core); its document folder is pure Dart',
    (repo, pkg, report) {
      const allowed = {
        'flutter',
        'flutter_riverpod',
        'material_ui',
        'meta',
        'path',
        'dovo_data',
        'dovo_library',
        'dovo_platform',
        'dovo_render',
        'dovo_ui_kit',
      };
      for (final dep in {...pkg.pubspec.dependencies, ...pkg.pubspec.overrides}) {
        if (!allowed.contains(dep)) report(pkg.pubspecPath, 'dependency `$dep` is not one of ${allowed.join(', ')}');
      }
      for (final dep in pkg.pubspec.devDependencies) {
        if (dep.startsWith('dovo_') && dep != 'dovo_test_support' && !allowed.contains(dep)) report(pkg.pubspecPath, 'dev dependency `$dep` is not allowed');
      }
      for (final file in pkg.dartFiles) {
        for (final uri in file.uris) {
          if (packageOf(uri) == 'dovo_editor_core') report(file.repoPath, 'imports `$uri`: the photo editor never uses the video core (rules H and X)');
        }
      }
      for (final file in pkg.dartFiles.where((f) => f.packagePath.startsWith('lib/src/editor/document/'))) {
        for (final uri in file.uris) {
          final p = packageOf(uri);
          if (uri == 'dart:ui' || p == 'flutter' || p == 'flutter_riverpod' || p == 'material_ui') {
            report(file.repoPath, 'imports `$uri`: the photo document, history and store are pure Dart (rule H)');
          } else if (p == 'dovo_render' && !renderPureBarrels.contains(uri)) {
            report(file.repoPath, 'imports `$uri`: the photo document uses only ${renderPureBarrels.join(', ')} (rule H)');
          }
        }
      }
    },
  ),
];

/// The media packages by medium (ENGINE_TODO §7.2), with the folders of a merged package as the
/// packages they were. A media package never uses another medium's package (rule X).
const mediaGroups = <String, Set<String>>{
  'video': {'dovo_video', 'dovo_editor_core'},
  'photo': {'dovo_photo'},
  'documents': {'dovo_documents', 'dovo_documents_viewers', 'dovo_pdf'},
  // Not built yet; the rules hold it to the same layer from its first file.
  'music': {'dovo_music'},
};

/// The shared layer and the engine's Dart doors (ENGINE_TODO §7.2), below the media packages.
const sharedPackages = <String>{
  'dovo_library',
  'dovo_ai',
  'dovo_data',
  'dovo_ui_kit',
  'dovo_platform',
  'dovo_playback',
  'dovo_render',
};

/// The app shell package: with the app root (lib/), the only code that uses every media package,
/// and used by the app root alone (rule S).
const appShellPackage = 'dovo_features';

/// The 1.2.0 AI packages (AI_STUDIO_PLAN §3.1, ARCH v1.2 §4.1); rules 14 and 15 scan their lib/ and
/// tool/ code. `dovo_ai`, `dovo_ai_ui` and `dovo_ai_genkit` arrive with AIS-43/AIS-42.
const aiPackages = <String>{
  'dovo_ai_providers',
  'dovo_ai_studio',
  'dovo_ai_core',
  'dovo_ai_ui',
  'dovo_ai_genkit',
};

/// The only file of the AI packages that may construct an `HttpClient` (rule 14).
const httpClientSite = 'packages/dovo_ai/lib/src/providers/transport/http_transport.dart';

/// Logging-call arguments (exact source text, trimmed) that rule 15 accepts although they are not
/// plain string literals. Each entry must interpolate nothing but counts, ids, status codes or
/// durations; add one only with a comment naming the call site. Empty: every log is a literal.
const aiLogFormatAllowList = <String>{};

/// A rule over several packages (rules 14 and 15); it runs while any of [packages] exists.
class RepoRule {
  const RepoRule(this.id, this.packages, this.summary, this._check);

  final String id;
  final Set<String> packages;
  final String summary;
  final void Function(RepoTree repo, void Function(String location, String message) report) _check;

  List<Violation> check(RepoTree repo) {
    if (!packages.any(repo.hasPackage)) return const [];
    final out = <Violation>[];
    _check(repo, (location, message) => out.add(Violation(id, location, message)));
    return out;
  }
}

/// The lib/ and tool/ Dart files of every AI package in [repo].
Iterable<DartFileView> _aiShippedFiles(RepoTree repo) sync* {
  for (final name in aiPackages) {
    final pkg = repo.package(name);
    if (pkg == null) continue;
    yield* pkg.dartFiles.where((f) => f.packagePath.startsWith('lib/') || f.packagePath.startsWith('tool/'));
  }
}

int _lineAt(String text, int offset) => '\n'.allMatches(text.substring(0, offset)).length + 1;

/// The offset of the `)` closing the `(` at [open] in [code] (strings already blanked), or -1.
int _closingParen(String code, int open) {
  var depth = 0;
  for (var i = open; i < code.length; i++) {
    if (code[i] == '(') depth++;
    if (code[i] == ')') {
      depth--;
      if (depth == 0) return i;
    }
  }
  return -1;
}

/// Rule 15's logging calls: `print`, `debugPrint`, a bare `log`, `developer.log` and
/// `stdout`/`stderr` writes. Method calls such as `math.log(` or `ledger.log(` are not logging.
final _logCall = RegExp(
  r'(?<![A-Za-z0-9_$.])(?:print|debugPrint|log)\s*\(|(?<![A-Za-z0-9_$.])developer\s*\.\s*log\s*\(|(?<![A-Za-z0-9_$.])(?:stdout|stderr)\s*\.\s*(?:write|writeln|writeAll)\s*\(',
);

/// AI_STUDIO_PLAN §3.1 rules 14 and 15.
final repoRules = <RepoRule>[
  RepoRule(
    '14',
    aiPackages,
    'HttpClient( is constructed in the AI packages only in dovo_ai/lib/src/providers/transport/http_transport.dart',
    (repo, report) {
      final construct = RegExp(r'(?<![A-Za-z0-9_$])HttpClient\s*(?:\(|\.\s*new\b)');
      for (final file in _aiShippedFiles(repo)) {
        if (file.repoPath == httpClientSite) continue;
        final code = blankNonCode(file.source, blankStrings: true);
        for (final m in construct.allMatches(code)) {
          report('${file.repoPath}:${_lineAt(code, m.start)}', 'constructs an HttpClient: only $httpClientSite may (rule 14)');
        }
      }
    },
  ),
  RepoRule(
    '15',
    aiPackages,
    'no `?key=` in AI package sources; no AI package log call takes a body, response, key or caption',
    (repo, report) {
      for (final file in _aiShippedFiles(repo)) {
        for (final m in '?key='.allMatches(file.source)) {
          report('${file.repoPath}:${_lineAt(file.source, m.start)}', 'contains `?key=`: keys go in a header, never in a URL (rule 15)');
        }
        final code = blankNonCode(file.source, blankStrings: true);
        final withStrings = blankNonCode(file.source, blankStrings: false);
        for (final m in _logCall.allMatches(code)) {
          final open = m.end - 1;
          final close = _closingParen(code, open);
          if (close < 0) continue;
          final raw = withStrings.substring(open + 1, close).trim();
          if (aiLogFormatAllowList.contains(raw)) continue;
          final leftover = code.substring(open + 1, close).replaceAll(RegExp(r'''\br(?=['"])|['"\s,]'''), '');
          final interpolates = RegExp(r'\$[A-Za-z_{]').hasMatch(raw);
          if (leftover.isNotEmpty || interpolates) {
            report('${file.repoPath}:${_lineAt(code, m.start)}',
                'logs `${raw.length > 40 ? '${raw.substring(0, 40)}…' : raw}`: AI packages log only string literals (rule 15)');
          }
        }
      }
    },
  ),
  RepoRule(
    'X',
    {for (final group in mediaGroups.values) ...group},
    'media packages never use each other, and only the app shell (dovo_features, the app root) uses one',
    (repo, report) {
      final media = {for (final group in mediaGroups.values) ...group};
      for (final name in _unmergedPackageNames(repo)) {
        if (name == appShellPackage) continue;
        final own = mediaGroups.values.firstWhere((g) => g.contains(name), orElse: () => const <String>{});
        _forbidPackages(
          repo.package(name)!,
          null,
          report,
          isForbidden: (dep) => media.contains(dep) && !own.contains(dep),
          why: own.isEmpty
              ? 'only the app shell uses a media package; shared code takes a port the app root fills (rule X)'
              : 'media packages never use each other; shared needs go down to a shared package, actions across media are ports (rule X)',
        );
      }
    },
  ),
  // ENGINE_TODO §7.2 layers: the app shell is the top layer, under the app root only. What a media
  // package needs from it (page chrome, the storage contract, the rewrap port) moves down to a
  // shared package, and the root wires the shell to the media packages.
  RepoRule(
    'S',
    {appShellPackage, for (final group in mediaGroups.values) ...group, ...sharedPackages},
    'only the app root (lib/) uses the app shell dovo_features: no media package (video, photo, documents, music) and no other package depends on or imports it',
    (repo, report) {
      // Whole packages, merged ones included: their manifests and every folder's files.
      for (final name in repo.packageNames) {
        if (name == appShellPackage) continue;
        final media = mediaGroups.values.any((g) => g.contains(name));
        _forbidPackages(
          repo.package(name)!,
          {appShellPackage},
          report,
          why: media
              ? 'a media package sits below the app shell; what it needs from it moves down to a shared package (rule S)'
              : 'only the app root uses the app shell (rule S)',
        );
      }
    },
  ),
];

// ---------------------------------------------------------------------------------------------
// 1.2.0 (INT-101): ARCH v1.2 §4.2 rules 20–31 and the V2-04 flag rule F
// ---------------------------------------------------------------------------------------------

/// The plugins of rule 21 (no `dovo_*` dependency, no sockets). `dovo_secure_keys`'s
/// dependency check is rule 11's; rule 21 adds the socket ban for it.
const v12PluginPackages = <String>{
  'dovo_library_native',
  'dovo_pdf',
  'dovo_face_tracking',
  'dovo_media_analysis',
  'dovo_diarization',
  'dovo_secure_keys',
};

/// The 1.2.0 non-AI packages INT-101 creates (ARCH v1.2 §4.3).
const v12NewPackages = <String>{
  'dovo_library_core',
  'dovo_library_native',
  'dovo_pdf',
  'dovo_documents_viewers',
  'dovo_face_tracking',
  'dovo_search',
};

/// The AI packages rule 23 keeps out of dovo_features (`dovo_secure_keys` is rule 11's).
const v12AiPackagesForFeatures = <String>{
  'dovo_ai_providers',
  'dovo_ai',
  'dovo_ai_core',
  'dovo_ai_ui',
  'dovo_ai_studio',
  'dovo_ai_genkit',
};

/// Native source extensions scanned by the grep rules (21, 26, 27, 30).
const nativeExtensions = <String>{'.swift', '.kt', '.kts', '.java', '.m', '.mm', '.h', '.c', '.cc', '.cpp'};

/// Directories of a package whose code ships (lib/ and the native trees); tests, examples, tools
/// and pigeon inputs are not scanned by the grep rules.
bool _shipped(String packagePath) =>
    packagePath.startsWith('lib/') ||
    packagePath.startsWith('darwin/') ||
    packagePath.startsWith('ios/') ||
    packagePath.startsWith('macos/') ||
    packagePath.startsWith('android/src/main/');

/// Rule 30's and rule 31's 1.2.0 UI and content code outside the new packages: the new
/// dovo_features library directories and settings sections, the speed-test files ST-04 touches,
/// the core photo/colour/beauty code, the photo package and the editor's beauty code.
const v12ScannedDirs = <String>[
  'packages/dovo_features/lib/src/library/files/',
  'packages/dovo_features/lib/src/library/sources/',
  'packages/dovo_features/lib/src/library/desktop/',
  'packages/dovo_features/lib/src/library/thumbs/',
  'packages/dovo_features/lib/src/library/home/',
  'packages/dovo_features/lib/src/library/tabs/',
  'packages/dovo_features/lib/src/library/photos/',
  'packages/dovo_features/lib/src/library/selection/',
  'packages/dovo_features/lib/src/library/badges/',
  'packages/dovo_features/lib/src/library/filters/',
  'packages/dovo_features/lib/src/library/folders/',
  'packages/dovo_features/lib/src/library/organise/',
  'packages/dovo_features/lib/src/library/search/',
  'packages/dovo_features/lib/src/library/import/',
  'packages/dovo_features/lib/src/library/file_actions/',
  'packages/dovo_features/lib/src/more/settings/sections/',
  'packages/dovo_photo/lib/',
  'packages/dovo_video/lib/src/editor/panels/beauty/',
  'packages/dovo_video/lib/src/editor/panels/beauty_presets/',
  'packages/dovo_video/lib/src/editor/beauty/',
];

/// Rule 30's render directories (content: recipes, landmarks).
const v12CoreDirs = <String>[
  'packages/dovo_render/lib/src/photo/',
  'packages/dovo_render/lib/src/color/',
  'packages/dovo_render/lib/src/beauty/',
];

/// The speed-test files of ST-04 (rule 31).
const v12SpeedTestFiles = <String>[
  'packages/dovo_features/lib/src/more/tools/speed_consent_sheet.dart',
  'packages/dovo_features/lib/src/more/tools/dovo_speed_test_screen.dart',
  'packages/dovo_features/lib/src/more/tools/network_tool_providers.dart',
  'packages/dovo_features/lib/src/more/tools/network_format.dart',
];

/// The only file that may call `OpenNetworkConsent.accepted(` (rule 28, V2-23).
const openNetworkConsentSite = 'packages/dovo_features/lib/src/more/tools/speed_consent_sheet.dart';

/// The 1.2.0 build flags (V2-04) and the one file per package that reads them (rule F).
const v12Flags = <String>{'DOVO_PHOTO_EDITOR', 'DOVO_BEAUTY', 'DOVO_AI_STUDIO', 'DOVO_NATIVE_ENGINE', 'DOVO_PHOTO_TOOLS'};

/// File -> the 1.2.0 flags it may read. `editor_availability.dart` keeps AIS-01's
/// `DOVO_AI_STUDIO` read; `flags_v12.dart` re-exposes it instead of reading it again.
const v12FlagFiles = <String, Set<String>>{
  'packages/dovo_features/lib/src/flags.dart': v12Flags,
  'packages/dovo_video/lib/src/app/flags_v12.dart': {'DOVO_PHOTO_EDITOR', 'DOVO_BEAUTY'},
  'packages/dovo_video/lib/src/app/editor_availability.dart': {'DOVO_AI_STUDIO'},
  'packages/dovo_photo/lib/src/photo_flags.dart': {'DOVO_BEAUTY', 'DOVO_PHOTO_TOOLS'},
};

/// Native and Dart log-call arguments rule 30 accepts although they are not plain literals (exact
/// source text, trimmed). Each entry must log nothing but counts, ids, status codes or durations;
/// add one only with a comment naming the call site.
const v12LogFormatAllowList = <String>{
  // HOM-31: PdfCompressCoreTests.measured (packages/dovo_documents/darwin/Tests/Compress/), the
  // XCTest measurement lines for BUILD_STATE: fixture kinds, preset names and byte counts only.
  'hom31MeasurementLine',
};

/// The shipped files of [pkg] with [extensions] (fixture suffix stripped).
Iterable<SourceFileView> _shippedSources(PackageView pkg, Set<String> extensions) =>
    pkg.sourceFiles(extensions).where((f) => _shipped(f.packagePath));

/// The Dart files under any of [dirs] (repo-relative prefixes) in [repo].
Iterable<DartFileView> _dartFilesUnder(RepoTree repo, Iterable<String> dirs) sync* {
  final seen = <String>{};
  for (final dir in dirs) {
    final name = RegExp(r'^packages/([^/]+)/').firstMatch(dir)?[1];
    final pkg = name == null ? null : repo.package(name);
    if (pkg == null) continue;
    for (final f in pkg.dartFiles) {
      if (f.repoPath.startsWith(dir) && seen.add(f.repoPath)) yield f;
    }
  }
}

/// Checks [pkg]'s manifest and lib/ imports against [allowed] (plus the SDK and the package itself).
void _onlyAllowed(PackageView pkg, Set<String> allowed, void Function(String, String) report, String rule) {
  for (final dep in pkg.pubspec.dependencies) {
    if (!allowed.contains(dep)) report(pkg.pubspecPath, 'dependency `$dep` is not one of ${allowed.join(', ')} ($rule)');
  }
  for (final file in pkg.dartFiles.where((f) => f.packagePath.startsWith('lib/'))) {
    for (final uri in file.uris) {
      final p = packageOf(uri);
      if (uri == 'dart:ui' && !allowed.contains('flutter')) {
        report(file.repoPath, 'imports `$uri`: no Flutter in ${pkg.name} ($rule)');
      } else if (p != null && p != pkg.name && !allowed.contains(p)) {
        report(file.repoPath, 'imports `$uri`: lib/ may import only ${allowed.join(', ')} ($rule)');
      }
    }
  }
}

/// Reports Flutter and `dovo_*` dev dependencies of a pure package.
void _pureDevDependencies(PackageView pkg, Set<String> allowedDovo, void Function(String, String) report, String rule) {
  for (final dep in {...pkg.pubspec.devDependencies, ...pkg.pubspec.overrides}) {
    if (dep == 'flutter' || dep == 'flutter_test' || (dep.startsWith('dovo_') && dep != pkg.name && !allowedDovo.contains(dep))) {
      report(pkg.pubspecPath, 'dev dependency `$dep` is not allowed in the pure package ${pkg.name} ($rule)');
    }
  }
}

/// ARCH v1.2 §4.2 rules 20, 22, 23, 24 and 29 (one package each).
final v12DependencyRules = <DependencyRule>[
  DependencyRule(
    '16',
    'dovo_ai_core',
    'dovo_ai core (lib/src/core) is pure Dart (providers, meta, collection and the SDK)',
    (repo, pkg, report) {
      _onlyAllowed(pkg, const {'dovo_ai_providers', 'meta', 'collection'}, report, 'rule 16');
      _pureDevDependencies(pkg, const {'dovo_ai_providers'}, report, 'rule 16');
    },
  ),
  DependencyRule(
    '20',
    'dovo_library_core',
    "dovo_library core (lib/src/core) is pure Dart (dovo_data's domain and sqlite folders, meta, collection, crypto, path; dart:io only in lib/src/core/{store,import,inbox,actions,db,desktop}/)",
    (repo, pkg, report) {
      const allowed = {'dovo_data', 'dovo_domain', 'dovo_sqlite', 'meta', 'collection', 'crypto', 'path'};
      const ioDirs = ['store', 'import', 'inbox', 'actions', 'db', 'desktop'];
      _onlyAllowed(pkg, allowed, report, 'rule 20');
      _pureDevDependencies(pkg, const {'dovo_data', 'dovo_domain', 'dovo_sqlite'}, report, 'rule 20');
      for (final file in pkg.dartFiles) {
        final inLib = file.packagePath.startsWith('lib/');
        final ioAllowed = ioDirs.any((d) => file.packagePath.startsWith('lib/src/core/$d/'));
        for (final uri in file.uris) {
          final p = packageOf(uri);
          if (!inLib && (p == 'flutter' || p == 'flutter_test' || p == 'sky_engine')) {
            // lib/ imports are checked against the allowed set above.
            report(file.repoPath, 'imports `$uri`: no Flutter in dovo_library (rule 20)');
          } else if (inLib && !ioAllowed && (uri == 'dart:io' || uri == 'dart:isolate')) {
            report(file.repoPath, 'imports `$uri` outside lib/src/core/{${ioDirs.join(',')}}/ (rule 20)');
          }
        }
      }
    },
  ),
  DependencyRule(
    '22',
    'dovo_documents_viewers',
    "the dovo_documents viewers (lib/src/viewers) use dovo_ui_kit, dovo_library, the pdf folder, dovo_library_native, dovo_data's history folder, flutter_riverpod, characters only",
    (repo, pkg, report) {
      const allowed = {
        'flutter',
        'material_ui', // Flutter 3.50's home of the Material widgets (was package:flutter/material.dart)
        'dovo_ui_kit',
        'dovo_library',
        'dovo_library_core',
        'dovo_pdf',
        'dovo_library_native',
        'dovo_history',
        'flutter_riverpod',
        'characters',
      };
      _onlyAllowed(pkg, allowed, report, 'rule 22');
      final forbidden = {'dovo_features', 'dovo_search', 'dovo_ai', ...editorPackages, ...aiPackages};
      for (final dep in {...pkg.pubspec.devDependencies, ...pkg.pubspec.overrides}.where(forbidden.contains)) {
        report(pkg.pubspecPath, 'dev dependency `$dep`: documents never reach features, the editor, AI or search (rule 22)');
      }
    },
  ),
  DependencyRule(
    '23',
    'dovo_features',
    'dovo_features never imports an AI package or dovo_pdf (editor packages: rule 1; the key store: rule 11)',
    (repo, pkg, report) {
      _forbidPackages(
        pkg,
        {...v12AiPackagesForFeatures, 'dovo_pdf'},
        report,
        why: 'AI entry points are app-root callbacks and PDFs go through dovo_documents (rule 23)',
      );
    },
  ),
  DependencyRule(
    '24',
    'dovo_search',
    'dovo_library search (lib/src/search) is pure Dart (library core, dovo_ai, dovo_sqlite, meta, collection, characters)',
    (repo, pkg, report) {
      const allowed = {'dovo_library_core', 'dovo_ai', 'dovo_ai_core', 'dovo_data', 'dovo_sqlite', 'meta', 'collection', 'characters'};
      _onlyAllowed(pkg, allowed, report, 'rule 24');
      _pureDevDependencies(pkg, const {'dovo_library_core', 'dovo_ai', 'dovo_ai_core', 'dovo_data', 'dovo_sqlite'}, report, 'rule 24');
      for (final file in pkg.dartFiles.where((f) => !f.packagePath.startsWith('lib/'))) {
        for (final uri in file.uris) {
          final p = packageOf(uri);
          if (p == 'flutter' || p == 'flutter_test' || p == 'sky_engine') {
            report(file.repoPath, 'imports `$uri`: no Flutter in dovo_search (rule 24)');
          }
        }
      }
    },
  ),
  DependencyRule(
    '29',
    'dovo_video',
    'dovo_video reaches library files only through MediaAccessPort (no dovo_library, dovo_documents, dovo_search)',
    (repo, pkg, report) {
      // dovo_face_tracking, dovo_library_native and dovo_pdf (the PDF plugin folder) are rule 12's.
      _forbidPackages(
        pkg,
        const {'dovo_library', 'dovo_library_core', 'dovo_documents', 'dovo_documents_viewers', 'dovo_search'},
        report,
        why: 'the editor uses FaceTrackingPort and MediaAccessPort, adapted at the app root (rule 29)',
      );
    },
  ),
];

/// Socket-opening constructs banned in the rule 21 plugins (Dart, Swift, Kotlin, Java, C).
final _socketApi = RegExp(
  r'(?<![A-Za-z0-9_$])(?:HttpClient\s*\(|HttpClient\s*\.\s*new\b|(?:Raw)?(?:Secure)?Socket\s*\.\s*connect\b|WebSocket\s*\.\s*connect\b|HttpURLConnection\b|URLSession\b|NWConnection\b|OkHttpClient\b|java\.net\.Socket\b|CFStreamCreatePairWithSocketToHost\b)',
);

/// `print`-like native log calls (Swift, Kotlin, Java, ObjC) for rule 30.
final _nativeLogCall = RegExp(
  r'(?<![A-Za-z0-9_$.])(?:print|debugPrint|NSLog|os_log|println)\s*\(|(?<![A-Za-z0-9_$])(?:Log|logger|log)\s*\.\s*(?:v|d|i|w|e|wtf|debug|info|notice|warning|error|fault|trace|critical)\s*\(',
);

/// The offline packages of rule 18 (no sockets; models only through the consented downloader).
const offlinePackages = <String>{'dovo_diarization', 'dovo_media_analysis', 'dovo_search'};

/// The only package that may use Genkit (rule 19).
const genkitPackage = 'dovo_ai_genkit';

/// Imports and dependencies that open a network path around the injected `HttpTransport` (rule 19).
const _networkPackages = <String>{'http', 'dio', 'web_socket_channel', 'grpc'};

/// ARCH v1.2 §4.2 rules 18, 19, 21, 25–28, 30, 31 and F.
final v12RepoRules = <RepoRule>[
  RepoRule(
    '18',
    offlinePackages,
    'dovo_diarization, dovo_media_analysis and dovo_search open no sockets (Dart, Swift, Kotlin)',
    (repo, report) {
      for (final name in offlinePackages) {
        final pkg = repo.package(name);
        if (pkg == null) continue;
        for (final file in _shippedSources(pkg, {'.dart', ...nativeExtensions})) {
          final code = blankNonCode(file.source, blankStrings: true);
          for (final m in _socketApi.allMatches(code)) {
            report('${file.repoPath}:${_lineAt(code, m.start)}', 'uses `${m[0]!.trim()}`: ${pkg.name} is offline (rule 18)');
          }
        }
      }
    },
  ),
  RepoRule(
    '19',
    {genkitPackage, 'dovo_features', 'dovo_video', 'dovo_ai_providers', 'dovo_ai_studio'},
    'only dovo_ai_genkit uses package:genkit*, and it reaches the network only through the injected HttpTransport',
    (repo, report) {
      bool isGenkit(String name) => name == 'genkit' || name.startsWith('genkit_');
      for (final name in repo.packageNames.where((n) => n != genkitPackage)) {
        final pkg = repo.package(name)!;
        _forbidPackages(pkg, null, report, why: 'only $genkitPackage uses Genkit (rule 19)', isForbidden: isGenkit);
      }
      for (final file in repo.appLibFiles) {
        for (final uri in file.uris) {
          final p = packageOf(uri);
          if (p != null && isGenkit(p)) report(file.repoPath, 'imports `$uri`: only $genkitPackage uses Genkit (rule 19)');
        }
      }
      final genkit = repo.package(genkitPackage);
      if (genkit == null) return;
      _forbidPackages(genkit, _networkPackages, report, why: 'Genkit calls go through the injected HttpTransport (rule 19)');
      for (final file in _shippedSources(genkit, const {'.dart'})) {
        final code = blankNonCode(file.source, blankStrings: true);
        for (final m in _socketApi.allMatches(code)) {
          report('${file.repoPath}:${_lineAt(code, m.start)}',
              'uses `${m[0]!.trim()}`: Genkit calls go through the injected HttpTransport (rule 19)');
        }
      }
    },
  ),
  RepoRule(
    '21',
    v12PluginPackages,
    'the 1.2.0 plugins depend on no dovo_* package and open no sockets; face tracking loads models only from given paths',
    (repo, report) {
      for (final name in v12PluginPackages) {
        final pkg = repo.package(name);
        if (pkg == null) continue;
        if (name != 'dovo_secure_keys') {
          _forbidPackages(pkg, null, report, allowDovo: const {}, why: 'the 1.2.0 plugins are standalone (rule 21)');
        }
        for (final file in _shippedSources(pkg, {'.dart', ...nativeExtensions})) {
          final code = blankNonCode(file.source, blankStrings: true);
          for (final m in _socketApi.allMatches(code)) {
            report('${file.repoPath}:${_lineAt(code, m.start)}', 'uses `${m[0]!.trim()}`: plugins open no sockets (rule 21)');
          }
          if (name == 'dovo_face_tracking') {
            final withStrings = blankNonCode(file.source, blankStrings: false);
            for (final m in RegExp(r'https?://').allMatches(withStrings)) {
              report('${file.repoPath}:${_lineAt(withStrings, m.start)}',
                  'names a URL: face tracking loads models only from the paths it is given (rule 21)');
            }
          }
        }
      }
    },
  ),
  RepoRule(
    '25',
    {'dovo_render'},
    "dovo_render's pure barrels (plan, photo, beauty, image) and their folders use no Flutter, no dart:io or dart:isolate and no dovo_* but dovo_data's files barrel",
    (repo, report) {
      final pkg = repo.package('dovo_render')!;
      bool inScope(String p) =>
          renderPureBarrels.any((b) => p == 'lib/${b.split('/').last}') || renderPureFolders.any((d) => p.startsWith('lib/src/$d/'));
      for (final file in pkg.dartFiles.where((f) => inScope(f.packagePath))) {
        for (final uri in file.uris) {
          final p = packageOf(uri);
          final otherDovo = p != null && p.startsWith('dovo_') && p != pkg.name && uri != filesBarrel;
          final flutterBarrel = p == pkg.name && !renderPureBarrels.contains(uri);
          if (uri == 'dart:io' || uri == 'dart:isolate' || uri == 'dart:ui' || p == 'flutter' || otherDovo || flutterBarrel) {
            report(file.repoPath, 'imports `$uri`: the plan, photo and beauty data is pure Dart without dart:io (rule 25)');
          }
        }
      }
    },
  ),
  RepoRule(
    '26',
    {'dovo_library_core', 'dovo_library_native'},
    'only dovo_library lib/src/core/{store,import}/ write under the library root; only the Inbox touches the App Group; save-out is create-new only',
    (repo, report) {
      final writeApi = RegExp(
        r'\.\s*(?:writeAsBytes|writeAsBytesSync|writeAsString|writeAsStringSync|openWrite|rename|renameSync|delete|deleteSync|copy|copySync|createSync|setLastModified|setLastModifiedSync)\s*\(|\.\s*create\s*\(\s*recursive|FileMode\s*\.\s*(?:write|append|writeOnly|writeOnlyAppend)\b',
      );
      final library = repo.package('dovo_library_core');
      if (library != null) {
        for (final file in library.dartFiles.where((f) => f.packagePath.startsWith('lib/') && f.uris.contains('dart:io'))) {
          if (file.packagePath.startsWith('lib/src/core/store/') || file.packagePath.startsWith('lib/src/core/import/')) continue;
          final code = blankNonCode(file.source, blankStrings: true);
          for (final m in writeApi.allMatches(code)) {
            report('${file.repoPath}:${_lineAt(code, m.start)}',
                'writes files (`${m[0]!.trim()}`): only lib/src/core/store/ and lib/src/core/import/ write under the library root (rule 26)');
          }
        }
      }
      // The App Group container: only dovo_library_native's Inbox (any package, shipped code).
      final appGroup = RegExp(r'group\.com\.vecvel\.dovo|containerURL\s*\(\s*forSecurityApplicationGroupIdentifier');
      const inboxDir = 'packages/dovo_library/darwin/Classes/Inbox/';
      for (final name in repo.packageNames) {
        final pkg = repo.package(name)!;
        for (final file in _shippedSources(pkg, {'.dart', ...nativeExtensions})) {
          if (file.repoPath.startsWith(inboxDir)) continue;
          final code = blankNonCode(file.source, blankStrings: false);
          final lines = <int>{};
          for (final m in appGroup.allMatches(code)) {
            final line = _lineAt(code, m.start);
            if (lines.add(line)) report('${file.repoPath}:$line', 'touches the App Group container: only the Inbox class may (rule 26)');
          }
        }
      }
      // Save-out is create-new only.
      final native = repo.package('dovo_library_native');
      if (native != null) {
        final overwrite = RegExp(
          r'replaceItemAt\s*\(|replaceItem\s*\(|openOutputStream\s*\([^)]*,\s*"|(?<![A-Za-z0-9_$])(?:overwrite|replace|replaceExisting)\s*:\s*true\b',
        );
        // Android save-out (HOM-22A) writes with openOutputStream(uri, "w") only into a URI it has
        // just created itself (MediaStore insert with IS_PENDING, or the system's
        // ACTION_CREATE_DOCUMENT result), which is the create-new rule; other files stay checked.
        const androidSaveOut = 'packages/dovo_library/android/src/main/kotlin/com/vecvel/dovo/library/exportout/AndroidFileOut.kt';
        for (final file in _shippedSources(native, {'.dart', ...nativeExtensions})) {
          final code = blankNonCode(file.source, blankStrings: false);
          for (final m in overwrite.allMatches(code)) {
            if (file.repoPath == androidSaveOut && m[0]!.startsWith('openOutputStream')) continue;
            report('${file.repoPath}:${_lineAt(code, m.start)}',
                'overwrites (`${m[0]!.trim()}`): save-out writes only to a URI it just created (rule 26)');
          }
        }
      }
    },
  ),
  RepoRule(
    '27',
    {'dovo_library_native', 'dovo_pdf', 'dovo_face_tracking', 'dovo_media_analysis'},
    'plugins open external sources read-only; PDF tools write only new files (from their own directories)',
    (repo, report) {
      final descriptorMode = RegExp(r'openFileDescriptor\s*\([^,()]+,\s*"([^"]*)"');
      final writable = RegExp(
        r'ParcelFileDescriptor\s*\.\s*MODE_(?:READ_WRITE|WRITE_ONLY|TRUNCATE|APPEND|CREATE)\b|(?<![A-Za-z0-9_])O_(?:RDWR|WRONLY|TRUNC|APPEND)\b|FileHandle\s*\(\s*(?:forUpdating|forWritingTo|forWritingAtPath|forUpdatingAtPath)\b',
      );
      final randomAccessWrite = RegExp(r'RandomAccessFile\s*\([^)]*"rw');
      final pdfWrite = RegExp(r'\.\s*write\s*\(\s*(?:to|toFile)\s*:|\.\s*writeTo\s*\(|dataRepresentation\s*\(');
      const pdfToolDirs = [
        'packages/dovo_documents/darwin/Classes/Tools/',
        'packages/dovo_documents/darwin/Classes/Annotate/',
        'packages/dovo_documents/darwin/Classes/Sign/',
        'packages/dovo_documents/darwin/Classes/Compress/',
        'packages/dovo_documents/android/src/main/kotlin/com/vecvel/dovo/documents/tools/',
        'packages/dovo_documents/android/src/main/kotlin/com/vecvel/dovo/documents/annotate/',
        'packages/dovo_documents/android/src/main/kotlin/com/vecvel/dovo/documents/sign/',
        'packages/dovo_documents/android/src/main/kotlin/com/vecvel/dovo/documents/compress/',
      ];
      const exportOutDir = 'packages/dovo_library/darwin/Classes/ExportOut/';
      for (final name in const ['dovo_library_native', 'dovo_pdf', 'dovo_face_tracking', 'dovo_media_analysis']) {
        final pkg = repo.package(name);
        if (pkg == null) continue;
        for (final file in _shippedSources(pkg, nativeExtensions)) {
          final withStrings = blankNonCode(file.source, blankStrings: false);
          for (final m in descriptorMode.allMatches(withStrings)) {
            if (m[1] != 'r') {
              report('${file.repoPath}:${_lineAt(withStrings, m.start)}', 'opens a source with mode "${m[1]}": sources are read-only (rule 27)');
            }
          }
          for (final m in randomAccessWrite.allMatches(withStrings)) {
            // The Android picker copier (HOM-20A) opens its OWN staging copy "rw" to resume a copy;
            // the picked source itself is read through a "r" descriptor, which stays checked above.
            if (file.repoPath == 'packages/dovo_library/android/src/main/kotlin/com/vecvel/dovo/library/pickers/PickerSupport.kt') continue;
            report('${file.repoPath}:${_lineAt(withStrings, m.start)}', 'opens a RandomAccessFile for writing: sources are read-only (rule 27)');
          }
          final code = blankNonCode(file.source, blankStrings: true);
          if (!file.repoPath.startsWith(exportOutDir)) {
            for (final m in writable.allMatches(code)) {
              report('${file.repoPath}:${_lineAt(code, m.start)}', 'opens for writing (`${m[0]!.trim()}`): sources are read-only (rule 27)');
            }
          }
          if (name == 'dovo_pdf' && !pdfToolDirs.any(file.repoPath.startsWith)) {
            for (final m in pdfWrite.allMatches(code)) {
              report('${file.repoPath}:${_lineAt(code, m.start)}',
                  'writes a PDF (`${m[0]!.trim()}`) outside the tool directories: viewers never write back (rule 27)');
            }
          }
        }
      }
    },
  ),
  RepoRule(
    '28',
    {'dovo_features', 'dovo_data_core'},
    'OpenNetworkConsent.accepted( only in dovo_features/lib/src/more/tools/speed_consent_sheet.dart',
    (repo, report) {
      final call = RegExp(r'(?<![A-Za-z0-9_$])OpenNetworkConsent\s*\.\s*accepted\b');
      // The declaration (`factory OpenNetworkConsent.accepted(…)` in dovo_data) creates nothing.
      final declaration = RegExp(r'(?<![A-Za-z0-9_$])factory\s+OpenNetworkConsent\s*\.\s*accepted\s*\(');
      for (final file in [...repo.allPackageLibFiles, ...repo.appLibFiles]) {
        if (file.repoPath == openNetworkConsentSite) continue;
        final code = blankNonCode(file.source, blankStrings: true)
            .replaceAllMapped(declaration, (m) => m[0]!.replaceAll(RegExp(r'[^\n]'), ' '));
        for (final m in call.allMatches(code)) {
          report('${file.repoPath}:${_lineAt(code, m.start)}', 'creates an OpenNetworkConsent: only $openNetworkConsentSite may (rule 28)');
        }
      }
    },
  ),
  RepoRule(
    '30',
    {...v12NewPackages, 'dovo_features', 'dovo_video', 'dovo_render', 'dovo_photo'},
    'no 1.2.0 package or surface logs names, paths, document or OCR text, labels, landmarks, captions or queries',
    (repo, report) {
      final dartFiles = <DartFileView>[
        for (final name in v12NewPackages)
          if (repo.package(name) case final pkg?) ...pkg.dartFiles.where((f) => f.packagePath.startsWith('lib/')),
        ..._dartFilesUnder(repo, [...v12ScannedDirs, ...v12CoreDirs]),
      ];
      for (final file in dartFiles) {
        final code = blankNonCode(file.source, blankStrings: true);
        final withStrings = blankNonCode(file.source, blankStrings: false);
        for (final m in _logCall.allMatches(code)) {
          final open = m.end - 1;
          final close = _closingParen(code, open);
          if (close < 0) continue;
          final raw = withStrings.substring(open + 1, close).trim();
          if (v12LogFormatAllowList.contains(raw)) continue;
          final leftover = code.substring(open + 1, close).replaceAll(RegExp(r'''\br(?=['"])|['"\s,]'''), '');
          if (leftover.isNotEmpty || RegExp(r'\$[A-Za-z_{]').hasMatch(raw)) {
            report('${file.repoPath}:${_lineAt(code, m.start)}', 'logs `${_short(raw)}`: 1.2.0 code logs only string literals (rule 30)');
          }
        }
      }
      for (final name in v12NewPackages) {
        final pkg = repo.package(name);
        if (pkg == null) continue;
        for (final file in _shippedSources(pkg, nativeExtensions)) {
          final code = blankNonCode(file.source, blankStrings: true);
          final withStrings = blankNonCode(file.source, blankStrings: false);
          for (final m in _nativeLogCall.allMatches(code)) {
            final open = m.end - 1;
            final close = _closingParen(code, open);
            if (close < 0) continue;
            final raw = withStrings.substring(open + 1, close).trim();
            if (v12LogFormatAllowList.contains(raw)) continue;
            // Literals only: no Swift `\(…)` or Kotlin `$x` / `${…}` interpolation, no `+` concatenation
            // of a value. A leading tag constant (Kotlin `Log.d(TAG, "…")`) is allowed.
            final args = code.substring(open + 1, close).replaceFirst(RegExp(r'^\s*TAG\s*,'), '');
            final leftover = args.replaceAll(RegExp(r'''['"\s,]'''), '');
            if (leftover.isNotEmpty || raw.contains(r'\(') || RegExp(r'\$[A-Za-z_{]').hasMatch(raw)) {
              report('${file.repoPath}:${_lineAt(code, m.start)}', 'logs `${_short(raw)}`: 1.2.0 native code logs only string literals (rule 30)');
            }
          }
        }
      }
    },
  ),
  RepoRule(
    '31',
    {'dovo_documents_viewers', 'dovo_ai_ui', 'dovo_features', 'dovo_video', 'dovo_photo'},
    'no Material chrome in the 1.2.0 UI files (documents, AI UI, new Home and settings files, speed test, photo and beauty)',
    (repo, report) {
      final pattern = RegExp('(?<![A-Za-z0-9_\$])(${forbiddenMaterialNames.join('|')})(?![A-Za-z0-9_\$])');
      final files = <DartFileView>[
        for (final name in const ['dovo_documents_viewers', 'dovo_ai_ui'])
          if (repo.package(name) case final pkg?) ...pkg.dartFiles.where((f) => f.packagePath.startsWith('lib/')),
        ..._dartFilesUnder(repo, [...v12ScannedDirs, ...v12SpeedTestFiles]),
      ];
      for (final file in files) {
        final code = blankNonCode(file.source, blankStrings: true);
        for (final m in pattern.allMatches(code)) {
          report('${file.repoPath}:${_lineAt(code, m.start)}', 'Material chrome `${m[1]}` (ARCH v1.2 §1.4, rule 31); use the Dovo kit component');
        }
      }
    },
  ),
  RepoRule(
    'F',
    {'dovo_features', 'dovo_video', 'dovo_photo'},
    'the 1.2.0 flags are read only in each package\'s flags file (V2-04)',
    (repo, report) {
      final read = RegExp(r'''(?:bool|int|String)\s*\.\s*(?:fromEnvironment|hasEnvironment)\s*\(\s*['"](DOVO_[A-Z_]+)['"]''');
      for (final file in [...repo.allPackageLibFiles, ...repo.appLibFiles]) {
        final code = blankNonCode(file.source, blankStrings: false);
        final allowed = v12FlagFiles[file.repoPath] ?? const <String>{};
        for (final m in read.allMatches(code)) {
          final flag = m[1]!;
          if (!v12Flags.contains(flag) || allowed.contains(flag)) continue;
          report('${file.repoPath}:${_lineAt(code, m.start)}', 'reads `$flag`: 1.2.0 flags are read only in the package flags file (V2-04)');
        }
      }
    },
  ),
];

String _short(String raw) => raw.length > 40 ? '${raw.substring(0, 40)}…' : raw;

/// The 1.2.0 fixtures in `test/architecture/fixtures/v12/` (see its README.md) and the exact rule
/// ids each must fire. Empty sets are positive controls.
const v12FixtureExpectations = <String, Set<String>>{
  'ok_v12_clean': <String>{},
  'r16_ai_depends_on_flutter': {'16'},
  'r18_search_opens_socket': {'18'},
  'r19_genkit_outside_genkit_package': {'19'},
  'r20_library_depends_on_flutter': {'20'},
  'r20_library_dart_io_outside_allowed': {'20'},
  'r21_plugin_depends_on_dovo_and_sockets': {'21'},
  'r21_face_tracking_downloads_model': {'21'},
  // The documents viewers' test and the editor reaching into each other's medium fire X as well.
  'r22_documents_depends_on_features_and_search': {'22', 'X', 'S'},
  'r23_features_imports_ai_and_pdf': {'23'},
  'r24_search_depends_on_flutter': {'24'},
  'r25_render_pure_folders_import_io_and_flutter': {'25'},
  'r26_library_writes_outside_store': {'26'},
  'r27_plugin_opens_source_for_writing': {'27'},
  'r28_open_network_consent_outside_sheet': {'28'},
  'r29_editor_imports_library': {'29', 'X'},
  'r30_v12_logs_content': {'30'},
  'r31_v12_material_chrome': {'31'},
  'rF_flag_read_outside_flags_file': {'F'},
};

/// Exact violation counts of the 1.2.0 fixtures.
const v12FixtureViolationCounts = <String, int>{
  'r16_ai_depends_on_flutter': 2,
  'r18_search_opens_socket': 2,
  'r19_genkit_outside_genkit_package': 3,
  'r20_library_depends_on_flutter': 4,
  'r20_library_dart_io_outside_allowed': 1,
  'r21_plugin_depends_on_dovo_and_sockets': 4,
  'r21_face_tracking_downloads_model': 1,
  'r22_documents_depends_on_features_and_search': 8,
  'r23_features_imports_ai_and_pdf': 2,
  'r24_search_depends_on_flutter': 2,
  'r25_render_pure_folders_import_io_and_flutter': 3,
  'r26_library_writes_outside_store': 4,
  'r27_plugin_opens_source_for_writing': 4,
  'r28_open_network_consent_outside_sheet': 2,
  'r29_editor_imports_library': 3,
  'r30_v12_logs_content': 4,
  'r31_v12_material_chrome': 3,
  'rF_flag_read_outside_flags_file': 2,
};

/// Runs every rule (1–12, 14–16, 18–31, A, B, D, F, H, L, P, X and M) against [repo].
List<Violation> checkAll(RepoTree repo) => <Violation>[
      for (final rule in dependencyRules) ...rule.check(repo),
      for (final rule in repoRules) ...rule.check(repo),
      for (final rule in v12DependencyRules) ...rule.check(repo),
      for (final rule in v12RepoRules) ...rule.check(repo),
      ...materialRule.check(repo),
    ];

/// Reports widget library imports and widget classes in the package's lib/ (rules 6 and 10).
void _forbidWidgetCode(PackageView pkg, void Function(String location, String message) report) {
  const widgetLibraries = {
    'package:flutter/widgets.dart',
    'package:flutter/material.dart',
    'package:flutter/cupertino.dart',
    'package:material_ui/material_ui.dart',
    'package:cupertino_ui/cupertino_ui.dart',
  };
  final widgetClass = RegExp(
    r'\b(?:extends|with|implements)\s+(?:StatelessWidget|StatefulWidget|InheritedWidget|RenderObjectWidget|State\s*<)',
  );
  for (final file in pkg.dartFiles.where((f) => f.packagePath.startsWith('lib/'))) {
    for (final uri in file.uris.where(widgetLibraries.contains)) {
      report(file.repoPath, 'imports `$uri`: no widget code in ${pkg.name}');
    }
    if (widgetClass.hasMatch(blankNonCode(file.source, blankStrings: true))) {
      report(file.repoPath, 'declares a widget: no widget code in ${pkg.name}');
    }
  }
}

/// Reports manifest entries and imports naming a package in [forbidden], or (when [allowDovo] is
/// given) any `dovo_*` package outside [allowDovo] and the package itself.
void _forbidPackages(
  PackageView pkg,
  Set<String>? forbidden,
  void Function(String location, String message) report, {
  Set<String>? allowDovo,
  bool Function(String name)? isForbidden,
  required String why,
}) {
  bool bad(String name) {
    if (name == pkg.name) return false;
    if (forbidden != null && forbidden.contains(name)) return true;
    if (isForbidden != null && isForbidden(name)) return true;
    if (allowDovo != null && name.startsWith('dovo_') && !allowDovo.contains(name)) return true;
    return false;
  }

  final sections = <String, Set<String>>{
    'dependencies': pkg.pubspec.dependencies,
    'dev_dependencies': pkg.pubspec.devDependencies,
    'dependency_overrides': pkg.pubspec.overrides,
  };
  for (final section in sections.entries) {
    for (final dep in section.value.where(bad)) {
      report(pkg.pubspecPath, '${section.key} lists `$dep`: $why');
    }
  }
  for (final file in pkg.dartFiles) {
    for (final uri in file.uris) {
      final p = packageOf(uri);
      if (p != null && bad(p)) report(file.repoPath, 'imports `$uri`: $why');
    }
  }
}

/// Every `packages/dovo_features/lib/**.dart` path listed under a ticket's **Owns** in the build
/// plan, mapped to the owning ticket id (so a new editor ticket that touches dovo_features shows
/// up as a drift in the scanned list).
Map<String, String> featureFilesOwnedInPlan(String plan) {
  final heading = RegExp(r'^#### ([A-Z]+-\d+) ');
  final ownedPath = RegExp(r'^\s+- `(packages/dovo_features/lib/[^`]+\.dart)`');
  final out = <String, String>{};
  String? ticket;
  var inOwns = false;
  for (final line in plan.split('\n')) {
    final h = heading.firstMatch(line);
    if (h != null) {
      ticket = h[1];
      inOwns = false;
      continue;
    }
    if (line.startsWith('- **Owns:**')) {
      inOwns = true;
      continue;
    }
    if (line.startsWith('- **') || line.startsWith('#')) {
      inOwns = false;
      continue;
    }
    final m = ownedPath.firstMatch(line);
    if (inOwns && ticket != null && m != null) out[m[1]!] = ticket;
  }
  return out;
}

/// The barrel of dovo_data's history folder.
const historyBarrel = 'package:dovo_data/history.dart';

/// The barrel of dovo_data's files folder: the file system port, atomic writes, the deletion
/// guard, app roots, locators and the document schema framework.
const filesBarrel = 'package:dovo_data/files.dart';

/// dovo_render's pure Dart barrels (no Flutter): the plan data, the photo recipe, beauty and the
/// image engine's contract. The core, the AI code and the photo document use only these;
/// `dovo_render.dart` and `fonts.dart` are the Flutter side.
const renderPureBarrels = {
  'package:dovo_render/plan.dart',
  'package:dovo_render/photo.dart',
  'package:dovo_render/beauty.dart',
  'package:dovo_render/image.dart',
};

/// The lib/src folders behind [renderPureBarrels] (rule 25).
const renderPureFolders = ['beauty', 'color', 'geometry', 'ids', 'image', 'media', 'photo', 'plan', 'text', 'time'];

/// Whether [packagePath] (relative to `packages/dovo_render/`) is the plugin side of dovo_render: its
/// barrel `bridge.dart` and `lib/src/bridge/` (rules 3, 4 and 7).
bool _inRenderBridge(String packagePath) => packagePath == 'lib/bridge.dart' || packagePath.startsWith('lib/src/bridge/');

/// Whether [uri] reaches dovo_render's plugin side: a `package:dovo_render/` URI of the bridge, or,
/// for a file of dovo_render at [fromPackagePath], a relative URI into it.
bool _isRenderBridgeUri(String uri, String? fromPackagePath) {
  const prefix = 'package:dovo_render/';
  if (uri.startsWith(prefix)) return _inRenderBridge('lib/${uri.substring(prefix.length)}');
  if (fromPackagePath == null || uri.contains(':')) return false;
  return _inRenderBridge(Uri.parse('file:///$fromPackagePath').resolve(uri).path.substring(1));
}

/// Platform channel and native interop names that only dovo_render's lib/src/bridge/ may use (rule 3).
final _platformChannel = RegExp(
  r'(?<![A-Za-z0-9_$])(?:MethodChannel|OptionalMethodChannel|EventChannel|BasicMessageChannel|BinaryMessenger|defaultBinaryMessenger|PlatformViewLink|AndroidView|UiKitView)(?![A-Za-z0-9_$])',
);

/// The package a `package:` URI belongs to. Inside a merged package ([mergedPackages]) each
/// folder counts as the package it was before the merge, so the old rules still hold between them.
String? packageOf(String uri) {
  final m = RegExp(r'^package:([^/]+)/(.*)$').firstMatch(uri);
  if (m == null) return null;
  final name = m.group(1)!;
  if (!mergedPackages.containsKey(name)) return name;
  return _areaPackageOf(name, m.group(2)!) ?? name;
}

/// A folder of a merged package: the package it was, and the directories it owns besides
/// `lib/src/<folder>/`, `lib/<folder>/`, `lib/<folder>.dart`, `lib/<folder>_testing.dart`, `test/<folder>/` and
/// `tool/<folder>/`. When the directories of several folders nest, the longest one owns a file.
class MergedArea {
  const MergedArea(this.package, [this.dirs = const []]);

  final String package;
  final List<String> dirs;
}

/// Packages that hold several former packages as folders (one package per part of the app,
/// ENGINE_TODO §7.2). Each folder is checked as the package it was (its files, its imports, and dev
/// dependencies derived from its tests' imports), so the rules keep their reach after a merge; the
/// merged manifest has its own rule.
const mergedPackages = <String, Map<String, MergedArea>>{
  'dovo_ai': {
    'core': MergedArea('dovo_ai_core'),
    'providers': MergedArea('dovo_ai_providers'),
    'studio': MergedArea('dovo_ai_studio'),
    'transcription': MergedArea('dovo_transcription'),
    // The speech and faces folders share the plugin's native trees.
    'speech': MergedArea('dovo_whisper', ['src/', 'ios/', 'android/']),
    'faces': MergedArea('dovo_face_tracking', ['src/', 'ios/', 'android/', 'pigeons/']),
  },
  'dovo_documents': {
    'viewers': MergedArea('dovo_documents_viewers'),
    'pdf': MergedArea('dovo_pdf', ['darwin/', 'android/', 'pigeons/']),
  },
  'dovo_data': {
    // The package's own former code; `dovo_data` now names the whole package.
    'data': MergedArea('dovo_data_core'),
    'domain': MergedArea('dovo_domain'),
    // The Android SQLite build (src/, android/) belongs to the sqlite folder.
    'sqlite': MergedArea('dovo_sqlite', ['src/', 'android/']),
    // The one undo history of the video, photo and PDF editors (pure Dart).
    'history': MergedArea('dovo_history'),
    // Generic file helpers of every media package (pure Dart with dart:io).
    'files': MergedArea('dovo_files'),
    // Resumable, verified downloads of pinned files (pure Dart with dart:io).
    'download': MergedArea('dovo_download'),
  },
  // The video editor with its pure-Dart core folder (lib/src/core/, barrels in lib/core/), checked
  // as the former core package by rule 2.
  'dovo_video': {
    'core': MergedArea('dovo_editor_core'),
  },
  // The namesake folder is `core` (its rules target `dovo_library_core`); the downloads folder owns
  // its directories inside the native trees.
  'dovo_library': {
    'core': MergedArea('dovo_library_core'),
    'native': MergedArea('dovo_library_native', ['darwin/', 'android/', 'pigeons/']),
    'downloads': MergedArea('dovo_downloads', [
      'darwin/Classes/Downloads/',
      'darwin/Tests/Downloads/',
      'darwin/dovo_library/Sources/dovo_library/Downloads/',
      'android/src/main/kotlin/com/vecvel/dovo/library/downloads/',
    ]),
    'search': MergedArea('dovo_search'),
  },
};

/// The former package of a path inside `<merged>/lib/` (`src/providers/x.dart`, `providers.dart`,
/// `core/model.dart`).
String? _areaPackageOf(String merged, String libPath) {
  for (final e in mergedPackages[merged]!.entries) {
    final a = e.key;
    if (libPath.startsWith('src/$a/') || libPath.startsWith('$a/') || libPath == '$a.dart' || libPath == '${a}_testing.dart') {
      return e.value.package;
    }
  }
  return null;
}

/// Whether [packagePath] (relative to `packages/<merged>/`) belongs to the folder [area].
bool _inArea(String merged, String packagePath, String area) {
  if (packagePath.startsWith('lib/')) return _areaPackageOf(merged, packagePath.substring(4)) == mergedPackages[merged]![area]!.package;
  if (packagePath.startsWith('test/$area/') || packagePath.startsWith('tool/$area/')) return true;
  int longest(MergedArea a) => a.dirs.where(packagePath.startsWith).fold(0, (n, d) => d.length > n ? d.length : n);
  final own = longest(mergedPackages[merged]![area]!);
  return own > 0 && mergedPackages[merged]!.values.every((a) => longest(a) <= own);
}

/// Merged packages whose code outside their folders is their own (the video editor beside its core
/// folder); every other merged package is all folders.
const _mergedWithOwnCode = {'dovo_video'};

/// [RepoTree.packageNames] with each merged package replaced by its folders, seen as the packages
/// they were (for the rules about who may import a folder), and kept itself when it has code of its
/// own ([_mergedWithOwnCode]).
List<String> _unmergedPackageNames(RepoTree repo) => [
      for (final name in repo.packageNames) ...[
        if (!mergedPackages.containsKey(name) || _mergedWithOwnCode.contains(name)) name,
        ...?mergedPackages[name]?.values.map((a) => a.package),
      ],
    ];

// ---------------------------------------------------------------------------------------------
// Repository view (real tree or a `.fixture` tree)
// ---------------------------------------------------------------------------------------------

/// A read-only view of a repository root: its `packages/*` and arbitrary files. Fixture trees use
/// [suffix] `.fixture` on every file name.
class RepoTree {
  RepoTree(this.root, {this.suffix = ''});

  final Directory root;
  final String suffix;
  final Map<String, PackageView?> _packages = {};

  bool hasPackage(String name) => package(name) != null;

  /// The names of every `packages/<name>/` that has a manifest, sorted.
  List<String> get packageNames {
    final dir = Directory('${root.path}/packages');
    if (!dir.existsSync()) return const [];
    return [
      for (final d in dir.listSync().whereType<Directory>())
        if (hasPackage(_baseName(d.path))) _baseName(d.path),
    ]..sort();
  }

  /// The package at `packages/<name>/` when it has a manifest; else, for a package merged into
  /// another ([mergedPackages]), its folder there; else null.
  PackageView? package(String name) => _packages.putIfAbsent(name, () {
        final dir = Directory('${root.path}/packages/$name');
        final manifest = File('${dir.path}/pubspec.yaml$suffix');
        if (manifest.existsSync()) return PackageView._(this, name, dir, Pubspec.parse(manifest.readAsStringSync()));
        for (final MapEntry(key: merged, value: areas) in mergedPackages.entries) {
          for (final MapEntry(key: area, value: was) in areas.entries) {
            if (was.package != name) continue;
            final mergedDir = Directory('${root.path}/packages/$merged');
            if (!File('${mergedDir.path}/pubspec.yaml$suffix').existsSync()) return null;
            return PackageView._area(this, name, mergedDir, merged, area);
          }
        }
        return null;
      });

  /// The lib/ Dart files of every package.
  List<DartFileView> get allPackageLibFiles => [
        for (final name in packageNames) ...package(name)!.dartFiles.where((f) => f.packagePath.startsWith('lib/')),
      ];

  /// The Dart files of the app's own `lib/`.
  List<DartFileView> get appLibFiles {
    final dir = Directory('${root.path}/lib');
    if (!dir.existsSync()) return const [];
    return [
      for (final f in dir.listSync(recursive: true).whereType<File>().toList()..sort((a, b) => a.path.compareTo(b.path)))
        if (f.path.endsWith('.dart$suffix'))
          () {
            final rel = f.path.substring(root.path.length + 1).replaceAll(Platform.pathSeparator, '/');
            final path = rel.substring(0, rel.length - suffix.length);
            return DartFileView(path, path, f.readAsStringSync());
          }(),
    ];
  }

  /// Contents of the file at repo-relative [path], or null when absent.
  String? readFile(String path) {
    final file = File('${root.path}/$path$suffix');
    return file.existsSync() ? file.readAsStringSync() : null;
  }
}

/// One package: its parsed manifest and its Dart files; or one folder of a merged package seen as
/// the package it was ([mergedPackages]): its files only, relative imports into lib/ as package
/// imports, and dev dependencies derived from its tests' and tools' imports.
class PackageView {
  PackageView._(this._repo, this.name, this.dir, Pubspec pubspec)
      : _dirName = name,
        _area = null,
        _pubspec = pubspec;

  PackageView._area(this._repo, this.name, this.dir, String merged, String area)
      : _dirName = merged,
        _area = area;

  final RepoTree _repo;
  final String name;
  final Directory dir;
  final String _dirName;
  final String? _area;
  Pubspec? _pubspec;
  List<DartFileView>? _files;

  /// The manifest, or for a merged folder the dependencies its imports use.
  Pubspec get pubspec {
    dartFiles;
    return _pubspec!;
  }

  String get pubspecPath => _area == null ? 'packages/$name/pubspec.yaml' : 'packages/$_dirName/ (folder $_area)';

  /// Directories never scanned: build output, tool caches, native dependency trees, vendored code.
  static const _skippedDirs = {'build', 'Pods', 'ephemeral', 'third_party', 'node_modules'};

  /// Every Dart file of this package, excluding hidden and skipped directories and nested
  /// packages (a directory with its own manifest, e.g. a plugin's `example/`).
  List<DartFileView> get dartFiles => _files ??= () {
        final area = _area;
        final files = [
          for (final (repoPath, packagePath, source) in _walk(const {'.dart'}))
            if (area == null || _inArea(_dirName, packagePath, area))
              area == null
                  ? DartFileView(repoPath, packagePath, source)
                  : DartFileView.withUris(repoPath, packagePath, source, [
                      for (final uri in directiveUris(source)) _asPackageUri(packagePath, uri),
                    ]),
        ];
        if (area != null) _pubspec = _derivedPubspec(files);
        return files;
      }();

  /// A relative URI of a merged package's file that lands in lib/, as a `package:` URI, so an
  /// import of another folder counts as an import of that folder's package.
  String _asPackageUri(String packagePath, String uri) {
    if (uri.contains(':')) return uri;
    final resolved = Uri.parse('file:///$packagePath').resolve(uri).path.substring(1);
    return resolved.startsWith('lib/') ? 'package:$_dirName/${resolved.substring(4)}' : uri;
  }

  Pubspec _derivedPubspec(List<DartFileView> files) {
    Set<String> used(bool lib) => {
          for (final f in files.where((f) => f.packagePath.startsWith('lib/') == lib))
            for (final uri in f.uris)
              if (packageOf(uri) case final p? when p != name) p,
        };
    // A folder's lib/ imports are checked as imports by each rule; only its tests and tools add
    // dev dependencies.
    return Pubspec._(name, const {}, used(false).difference(used(true)), const {});
  }

  final Map<String, List<SourceFileView>> _sources = {};

  /// Every file of this package with one of [extensions] (`.swift`, `.kt`, …; 1.2.0 grep rules),
  /// with the same exclusions as [dartFiles].
  List<SourceFileView> sourceFiles(Set<String> extensions) => _sources.putIfAbsent(
        (extensions.toList()..sort()).join(','),
        () {
          final area = _area;
          return [
            for (final (repoPath, packagePath, source) in _walk(extensions))
              if (area == null || _inArea(_dirName, packagePath, area)) SourceFileView(repoPath, packagePath, source),
          ];
        },
      );

  List<(String, String, String)> _walk(Set<String> extensions) {
    final suffix = _repo.suffix;
    final out = <(String, String, String)>[];
    void walk(Directory d, String rel) {
      final entries = d.listSync(followLinks: false)..sort((a, b) => a.path.compareTo(b.path));
      for (final e in entries) {
        final base = _baseName(e.path);
        if (e is Directory) {
          if (base.startsWith('.') || _skippedDirs.contains(base)) continue;
          if (File('${e.path}/pubspec.yaml$suffix').existsSync()) continue;
          walk(e, '$rel$base/');
        } else if (e is File && base.endsWith(suffix)) {
          final name = base.substring(0, base.length - suffix.length);
          final dot = name.lastIndexOf('.');
          if (dot < 0 || !extensions.contains(name.substring(dot))) continue;
          out.add(('packages/$_dirName/$rel$name', '$rel$name', e.readAsStringSync()));
        }
      }
    }

    walk(dir, '');
    return out;
  }
}

/// One non-Dart source file (1.2.0 grep rules).
class SourceFileView {
  SourceFileView(this.repoPath, this.packagePath, this.source);

  /// Path relative to the repo root.
  final String repoPath;

  /// Path relative to the package root.
  final String packagePath;
  final String source;
}

/// One Dart file with its directive URIs.
class DartFileView {
  DartFileView(this.repoPath, this.packagePath, this.source) : uris = directiveUris(source);

  DartFileView.withUris(this.repoPath, this.packagePath, this.source, this.uris);

  /// Path relative to the repo root, e.g. `packages/dovo_video/lib/core/model.dart`.
  final String repoPath;

  /// Path relative to the package root, e.g. `lib/core/model.dart`.
  final String packagePath;
  final String source;
  final List<String> uris;
}

/// The dependency sections of a pub manifest (block-style YAML, as pub writes and the repo uses).
class Pubspec {
  Pubspec._(this.name, this.dependencies, this.devDependencies, this.overrides);

  final String? name;
  final Set<String> dependencies;
  final Set<String> devDependencies;
  final Set<String> overrides;

  static Pubspec parse(String yaml) {
    String? name;
    final sections = <String, Set<String>>{
      'dependencies': <String>{},
      'dev_dependencies': <String>{},
      'dependency_overrides': <String>{},
    };
    Set<String>? current;
    int? childIndent;
    final topKey = RegExp(r'''^(["']?)([A-Za-z_][\w-]*)\1\s*:\s*(.*)$''');
    final childKey = RegExp(r'''^(\s+)(["']?)([A-Za-z_]\w*)\2\s*:''');
    for (final raw in yaml.split('\n')) {
      final line = _stripYamlComment(raw).trimRight();
      if (line.trim().isEmpty) continue;
      if (!line.startsWith(' ') && !line.startsWith('\t')) {
        final m = topKey.firstMatch(line);
        current = null;
        childIndent = null;
        if (m == null) continue;
        final key = m[2]!;
        final value = m[3]!.trim();
        if (key == 'name') name = _unquote(value);
        if (sections.containsKey(key)) {
          current = sections[key];
          if (value.startsWith('{') && value != '{}') {
            // Flow mapping on one line: `dependencies: {a: ^1.0.0, b: any}`.
            for (final part in value.substring(1, value.length - 1).split(',')) {
              final k = part.split(':').first.trim();
              if (k.isNotEmpty) current!.add(_unquote(k));
            }
            current = null;
          }
        }
        continue;
      }
      if (current == null) continue;
      final m = childKey.firstMatch(line);
      if (m == null) continue;
      final indent = m[1]!.length;
      childIndent ??= indent;
      if (indent == childIndent) current.add(m[3]!);
    }
    return Pubspec._(name, sections['dependencies']!, sections['dev_dependencies']!, sections['dependency_overrides']!);
  }

  static String _unquote(String s) {
    final t = s.trim();
    if (t.length >= 2 && (t[0] == '"' || t[0] == "'") && t[t.length - 1] == t[0]) return t.substring(1, t.length - 1);
    return t;
  }

  /// Removes a `#` comment that starts a line or follows whitespace outside quotes.
  static String _stripYamlComment(String line) {
    String? quote;
    for (var i = 0; i < line.length; i++) {
      final c = line[i];
      if (quote != null) {
        if (c == quote) quote = null;
      } else if (c == '"' || c == "'") {
        quote = c;
      } else if (c == '#' && (i == 0 || line[i - 1] == ' ' || line[i - 1] == '\t')) {
        return line.substring(0, i);
      }
    }
    return line;
  }
}

// ---------------------------------------------------------------------------------------------
// Dart source reading
// ---------------------------------------------------------------------------------------------

/// Returns [source] with comments replaced by spaces and, when [blankStrings], the contents of
/// string literals too (interpolated `${…}` code is kept). Offsets and newlines are preserved.
String blankNonCode(String source, {required bool blankStrings}) =>
    _Blanker(source, blankStrings).run();

class _Blanker {
  _Blanker(this.s, this.blankStrings) : out = List<int>.of(s.codeUnits);

  final String s;
  final bool blankStrings;
  final List<int> out;
  int i = 0;

  static final _identChar = RegExp(r'[A-Za-z0-9_$]');

  String run() {
    _code(inInterpolation: false);
    return String.fromCharCodes(out);
  }

  void _blank(int from, int to) {
    for (var k = from; k < to && k < out.length; k++) {
      if (out[k] != 0x0A) out[k] = 0x20;
    }
  }

  bool _at(String token) => s.startsWith(token, i);

  /// Lexes code until the end, or (inside `${…}`) until the unmatched `}`.
  void _code({required bool inInterpolation}) {
    var depth = 0;
    while (i < s.length) {
      final c = s[i];
      if (_at('//')) {
        final start = i;
        while (i < s.length && s[i] != '\n') {
          i++;
        }
        _blank(start, i);
      } else if (_at('/*')) {
        final start = i;
        var nesting = 0;
        while (i < s.length) {
          if (_at('/*')) {
            nesting++;
            i += 2;
          } else if (_at('*/')) {
            nesting--;
            i += 2;
            if (nesting == 0) break;
          } else {
            i++;
          }
        }
        _blank(start, i);
      } else if (c == "'" || c == '"') {
        _string(raw: false);
      } else if ((c == 'r' || c == 'R') &&
          i + 1 < s.length &&
          (s[i + 1] == "'" || s[i + 1] == '"') &&
          (i == 0 || !_identChar.hasMatch(s[i - 1]))) {
        i++;
        _string(raw: true);
      } else if (c == '{') {
        depth++;
        i++;
      } else if (c == '}') {
        if (inInterpolation && depth == 0) return;
        depth--;
        i++;
      } else {
        i++;
      }
    }
  }

  void _string({required bool raw}) {
    final q = s[i];
    final triple = s.startsWith('$q$q$q', i);
    final delimiter = triple ? '$q$q$q' : q;
    i += delimiter.length;
    var segment = i;
    while (i < s.length) {
      if (!raw && s[i] == r'\') {
        i += 2;
      } else if (_at(delimiter)) {
        if (blankStrings) _blank(segment, i);
        i += delimiter.length;
        return;
      } else if (!triple && s[i] == '\n') {
        break; // Unterminated single-line literal: stop at the line end.
      } else if (!raw && _at(r'${')) {
        if (blankStrings) _blank(segment, i);
        i += 2;
        _code(inInterpolation: true);
        i++; // the closing `}`
        segment = i;
      } else {
        i++;
      }
    }
    if (blankStrings) _blank(segment, i);
  }
}

/// The URIs named by the `import` and `export` directives (including conditional imports) at the
/// top of a Dart file. Parsing stops at the first declaration.
List<String> directiveUris(String source) {
  final s = blankNonCode(source, blankStrings: false);
  final uris = <String>[];
  var i = 0;
  if (s.startsWith('#!')) i = s.contains('\n') ? s.indexOf('\n') : s.length;
  final keyword = RegExp(r'(library|import|export|part)\b');
  final annotation = RegExp(r'@[A-Za-z_$][\w$]*(?:\.[A-Za-z_$][\w$]*)*');
  final quoted = RegExp(r'''(['"])(.*?)\1''');
  while (true) {
    while (i < s.length && s[i].trim().isEmpty) {
      i++;
    }
    if (i >= s.length) break;
    final at = annotation.matchAsPrefix(s, i);
    if (at != null) {
      i = at.end;
      while (i < s.length && s[i].trim().isEmpty) {
        i++;
      }
      if (i < s.length && s[i] == '(') {
        var depth = 0;
        do {
          if (s[i] == '(') depth++;
          if (s[i] == ')') depth--;
          i++;
        } while (i < s.length && depth > 0);
      }
      continue;
    }
    final m = keyword.matchAsPrefix(s, i);
    if (m == null) break;
    final end = s.indexOf(';', i);
    if (end < 0) break;
    if (m[1] == 'import' || m[1] == 'export') {
      for (final q in quoted.allMatches(s.substring(i, end))) {
        uris.add(q[2]!);
      }
    }
    i = end + 1;
  }
  return uris;
}

/// Identifiers in already-blanked code (test helper).
Set<String> identifiersIn(String code) =>
    RegExp(r'[A-Za-z_$][A-Za-z0-9_$]*').allMatches(code).map((m) => m[0]!).toSet();

// ---------------------------------------------------------------------------------------------
// Helpers
// ---------------------------------------------------------------------------------------------

String _baseName(String path) => path.split(Platform.pathSeparator).last;

String _describe(List<Violation> violations) =>
    violations.isEmpty ? 'no violations' : violations.map((v) => '  $v').join('\n');

/// The repository root: the nearest ancestor of the working directory that holds the app
/// manifest and `packages/` (`flutter test` runs from the app root).
Directory _findRepoRoot() {
  var dir = Directory.current.absolute;
  while (true) {
    if (File('${dir.path}/pubspec.yaml').existsSync() &&
        Directory('${dir.path}/packages').existsSync() &&
        Directory('${dir.path}/test/architecture').existsSync()) {
      return dir;
    }
    final parent = dir.parent;
    if (parent.path == dir.path) {
      throw StateError('repository root not found above ${Directory.current.path}');
    }
    dir = parent;
  }
}
