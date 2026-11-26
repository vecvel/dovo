// OWNER: AI-08
//
// ARCH §4.2 rule 6: dovo_transcription is pure Dart logic. It may depend on dovo_editor_core,
// dovo_whisper and dovo_data only, never on the engine packages, dovo_editor, dovo_features or
// widget libraries.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const _allowedDovo = {'dovo_editor_core', 'dovo_whisper', 'dovo_data'};
const _forbiddenFragments = ['dovo_editor_engine', 'dovo_playback', 'dovo_editor/', 'dovo_features', 'dovo_ui_kit', 'dovo_platform'];

void main() {
  final root = Directory.current.path.endsWith('dovo_transcription') ? Directory.current : Directory('packages/dovo_transcription');

  test('pubspec depends on no dovo package beyond core, whisper and data', () {
    final lines = File('${root.path}/pubspec.yaml').readAsLinesSync();
    final deps = <String>{};
    var inDeps = false;
    for (final l in lines) {
      if (RegExp(r'^\S').hasMatch(l)) inDeps = l.startsWith('dependencies:');
      final m = RegExp(r'^  (dovo_\w+):').firstMatch(l);
      if (inDeps && m != null) deps.add(m.group(1)!);
    }
    expect(deps, _allowedDovo);
  });

  test('lib/ imports only allowed packages and no widget or UI library', () {
    final files = Directory('${root.path}/lib').listSync(recursive: true).whereType<File>().where((f) => f.path.endsWith('.dart'));
    expect(files, isNotEmpty);
    final importRe = RegExp(r'''^\s*(?:import|export)\s+['"]([^'"]+)['"]''', multiLine: true);
    for (final f in files) {
      final isTesting = f.path.endsWith('lib/testing.dart');
      for (final m in importRe.allMatches(f.readAsStringSync())) {
        final uri = m.group(1)!;
        for (final bad in _forbiddenFragments) {
          expect(uri.contains(bad), isFalse, reason: '${f.path} imports $uri');
        }
        if (uri.startsWith('package:dovo_')) {
          final pkg = uri.substring('package:'.length).split('/').first;
          expect(_allowedDovo.contains(pkg) || pkg == 'dovo_transcription', isTrue, reason: '${f.path} imports $uri');
        }
        expect(uri.startsWith('package:flutter/'), isFalse, reason: '${f.path} imports Flutter UI: $uri (${isTesting ? 'testing' : 'lib'})');
      }
    }
  });
}
