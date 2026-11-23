// OWNER: AIS-11
//
// "No secret is logged (grep)" (AIS-11 acceptance; AIS rule 30, G-S4): no Dart, Swift or Kotlin
// source of the plugin (lib/, ios/Classes/, android/src/main/ and the example host's lib/) calls a
// log or print API, and no native error message interpolates anything but an OS status or a
// constant limit. The generated Pigeon files are scanned too. Comments are ignored.

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Log / print calls per language.
final _logCalls = <String, RegExp>{
  '.dart': RegExp(r'(?<![A-Za-z0-9_$.])(?:print|debugPrint|log|debugPrintStack)\s*\(|\bdeveloper\s*\.\s*log\s*\(|\bstdout\s*\.|\bstderr\s*\.'),
  '.swift': RegExp(r'(?<![A-Za-z0-9_$.])(?:print|debugPrint|NSLog|os_log|dump)\s*\(|\bLogger\s*\(|\.(?:debug|info|notice|error|fault|warning|trace|critical)\s*\(\s*"'),
  '.kt': RegExp(r'(?<![A-Za-z0-9_$.])(?:println|print)\s*\(|\bLog\s*\.\s*(?:v|d|i|w|e|wtf)\s*\(|\bTimber\b|\bLogger\b'),
};

/// Strips `//` line comments and `/* */` block comments (good enough for these sources: no
/// comment markers inside string literals that matter here).
String _stripComments(String code) =>
    code.replaceAll(RegExp(r'/\*[\s\S]*?\*/'), '').split('\n').map((l) => l.replaceFirst(RegExp(r'(^|\s)//.*$'), '')).join('\n');

List<File> _sources(List<String> dirs) => [
      for (final d in dirs)
        if (Directory(d).existsSync())
          ...Directory(d)
              .listSync(recursive: true)
              .whereType<File>()
              .where((f) => _logCalls.keys.any(f.path.endsWith) && !f.path.contains('/build/') && !f.path.contains('/.dart_tool/')),
    ];

void main() {
  final roots = ['lib', 'ios/Classes', 'android/src/main', 'example/lib'];

  test('the plugin sources exist where this test looks', () {
    final paths = _sources(roots).map((f) => f.path).toList();
    expect(paths, contains(endsWith('lib/src/platform_secure_key_store.dart')));
    expect(paths, contains(endsWith('ios/Classes/Keychain/KeychainKeyStore.swift')));
    expect(paths, contains(endsWith('ios/Classes/Glue/SecureKeysHostApiImpl.swift')));
    expect(paths, contains(endsWith('ios/Classes/Glue/SecureKeysApi.g.swift')));
  });

  test('no source logs or prints', () {
    final offenders = <String>[];
    for (final f in _sources(roots)) {
      final ext = _logCalls.keys.firstWhere(f.path.endsWith);
      final code = _stripComments(f.readAsStringSync());
      for (final m in _logCalls[ext]!.allMatches(code)) {
        final line = '\n'.allMatches(code.substring(0, m.start)).length + 1;
        offenders.add('${f.path}:$line `${m[0]}`');
      }
    }
    expect(offenders, isEmpty, reason: 'rule 30: the key store never logs (accounts, secrets or messages that could carry one)');
  });

  test('native error messages interpolate only an OS status or a constant limit', () {
    final interpolation = RegExp(r'\\\(([^)]*)\)');
    const allowed = {'status', 'Self.maxSecretBytes', 'maxAccountLength'};
    final offenders = <String>[];
    for (final f in _sources(['ios/Classes'])) {
      if (f.path.endsWith('.g.swift')) continue; // generated: description of its own messages only
      final code = _stripComments(f.readAsStringSync());
      for (final m in interpolation.allMatches(code)) {
        if (!allowed.contains(m[1]!.trim())) offenders.add('${f.path}: \\(${m[1]})');
      }
    }
    expect(offenders, isEmpty);
  });
}
