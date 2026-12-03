// OWNER: HOM-20
//
// BUILD_PLAN HOM-20: a 2 GB import keeps memory flat (ARCH v1.2 §10 "Import copy"). The source is a
// generated sparse file (local test media only). FIX-S2Q-6: `dart test` runs suites as isolates of
// one VM, so the VM's resident set also grows with whatever runs next to this suite (it failed at
// +76.9 MB next to `property_test` under -j 2). The import therefore runs in a child process of its
// own (import_memory_child.dart), which measures its own growth from a baseline taken after a
// warm-up import to the peak while the worker isolate streams the file with one 1 MiB buffer.
// The default size is 2 GiB; set DV_IMPORT_TEST_BYTES to run smaller (e.g. on a machine without
// the free disk space), and the copy throughput is printed against a plain OS copy (`File.copy`)
// of the same file for the §10 budget.

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:test/test.dart';

import '../support/sqlite_open.dart';
import 'import_harness.dart';

const String _child = 'test/core/import/import_memory_child.dart';

void main() {
  setUpAll(useHostSqlite);
  final size = int.tryParse(Platform.environment['DV_IMPORT_TEST_BYTES'] ?? '') ?? 2 * 1024 * 1024 * 1024;

  test('a ${size >> 20} MiB import keeps memory flat', () async {
    final script = File(_child);
    expect(script.existsSync(), isTrue, reason: 'run from the dovo_library package root');
    final src = tempDir('hom20_big_src_');
    final root = tempDir('hom20_big_lib_').path;
    final file = File('${src.path}/Big Video.mov');
    final raf = file.openSync(mode: FileMode.write);
    raf.truncateSync(size); // sparse: no disk use for the source
    raf.setPositionSync(size - 4);
    raf.writeFromSync(const [1, 2, 3, 4]);
    raf.closeSync();
    final warm = sourceFile(src, 'Warm.mov', bytesOf(4 * 1024 * 1024, seed: 5));

    final (dart, packages) = await _dartAndPackages();
    final run = await Process.run(dart, [
      if (packages != null) '--packages=$packages',
      script.path,
      file.path,
      warm.path,
      root,
    ]);
    final line = LineSplitter.split(run.stdout as String).where((l) => l.startsWith('DV_IMPORT_RSS ')).firstOrNull;
    expect(run.exitCode, 0, reason: 'child failed: ${run.stderr}');
    expect(line, isNotNull, reason: 'child printed no measurement');
    final m = jsonDecode(line!.substring('DV_IMPORT_RSS '.length)) as Map<String, Object?>;
    expect(m['state'], 'done');
    expect(m['size'], size);
    final growthMb = ((m['peak']! as int) - (m['baseline']! as int)) / (1024 * 1024);
    expect(growthMb, lessThan(64), reason: 'the import process grew by ${growthMb.toStringAsFixed(1)} MB');

    // Throughput against a plain OS copy of the same file (informational; the §10 budget is
    // measured on the device tiers). `File.copy` is the platform's own copy (copyfile, sendfile or
    // CopyFileW), so it runs on every host; a `cp` process needs Git's usr/bin on Windows
    // (FIX-S1Q-A4). The library copy goes first, so the disk holds at most one real copy at a time.
    Directory(root).deleteSync(recursive: true);
    final copyWatch = Stopwatch()..start();
    final copy = await file.copy('${src.path}/copy.out');
    copyWatch.stop();
    await copy.delete();
    // ignore: avoid_print
    print('import ${m['ms']} ms, os copy ${copyWatch.elapsedMilliseconds} ms, rss growth ${growthMb.toStringAsFixed(1)} MB');
  }, timeout: const Timeout(Duration(minutes: 10)));
}

/// The Dart VM and package config to run the child with. Under `dart test` that is this process's
/// own; under `flutter test` (whose executable is the Flutter test shell and which can't report a
/// package config) it is the SDK's `dart` and the nearest `.dart_tool/package_config.json`.
Future<(String, String?)> _dartAndPackages() async {
  try {
    final config = await Isolate.packageConfig;
    final exe = Platform.resolvedExecutable;
    if (!exe.contains('flutter_tester')) return (exe, config?.toFilePath());
  } on UnsupportedError {
    // flutter test
  }
  final flutterRoot = Platform.environment['FLUTTER_ROOT'];
  final sdkDart = flutterRoot == null ? null : File('$flutterRoot/bin/dart');
  final dart = sdkDart != null && sdkDart.existsSync() ? sdkDart.path : 'dart';
  String? packages;
  for (var dir = Directory.current.absolute; ; dir = dir.parent) {
    final candidate = File('${dir.path}/.dart_tool/package_config.json');
    if (candidate.existsSync()) {
      packages = candidate.path;
      break;
    }
    if (dir.parent.path == dir.path) break;
  }
  return (dart, packages);
}
