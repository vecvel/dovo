// OWNER: AIS-22
//
// The size budget of the bundled Noto fonts (AI_STUDIO_PLAN D-60, AIS-22; ARCH §10.3, V-S11):
// at most 8 MB added to the compressed iOS and Android download. Reports the compressed size of
// every Noto file, per family and in total, against the budget, and when it is exceeded the
// families to drop in D-60's fixed order (Noto Naskh Arabic, then Noto Sans Sinhala).
//
//   dart run tool/measure_font_budget.dart                      # estimate: deflate the package's noto/ files
//   dart run tool/measure_font_budget.dart --archive=<file>     # measured: an .ipa / .apk / .aab / .zip
//   dart run tool/measure_font_budget.dart --app=<dir>          # a built Runner.app (or any build dir)
//   ... --budget=<bytes>                                        # another budget (default 8 MB)
//
// * --archive reads the archive's zip central directory and sums the compressed sizes of the
//   entries below `danaview_editor_fonts/noto/`: exactly what those files add to that archive
//   (the font and asset manifests grow by a few hundred bytes more, reported as overhead).
//   `flutter build ipa --release --no-codesign` writes no .ipa, so zip the archive's
//   `Products/Applications/Runner.app` as `Payload/Runner.app` first, or pass the .app to --app.
// * --app and the default deflate each file with zlib at level 6 (the zip default).
// * Exit code: 0 within budget, 1 over budget, 2 usage or input error.
//
// Privacy (rule 30): prints only bundle-relative asset paths of the font files.

import 'dart:io';
import 'dart:typed_data';

/// The budget of D-60: 8 MB (MiB) added to the compressed download.
const int notoBudgetBytes = 8 * 1024 * 1024;

/// D-60's drop order when the budget is exceeded (directory names below `noto/`).
const List<String> notoDropOrder = ['notonaskharabic', 'notosanssinhala'];

/// The path marker of the bundled Noto files inside a build (asset keys keep the package name).
const String notoAssetMarker = 'danaview_editor_fonts/noto/';

/// One Noto file of a measurement.
typedef NotoFile = ({String path, int rawBytes, int compressedBytes});

/// The measurement of the Noto set.
final class NotoBudgetReport {
  /// A report over [files] against [budget].
  NotoBudgetReport(List<NotoFile> files, {this.budget = notoBudgetBytes})
      : files = List<NotoFile>.unmodifiable(<NotoFile>[...files]..sort((a, b) => a.path.compareTo(b.path)));

  /// The measured files, sorted by path.
  final List<NotoFile> files;

  /// The budget in bytes.
  final int budget;

  /// Total uncompressed bytes.
  int get rawBytes => files.fold<int>(0, (a, f) => a + f.rawBytes);

  /// Total compressed bytes (the download delta).
  int get compressedBytes => files.fold<int>(0, (a, f) => a + f.compressedBytes);

  /// Whether the compressed total fits the budget.
  bool get withinBudget => compressedBytes <= budget;

  /// Compressed bytes per family directory (`notosansarabic`, …).
  Map<String, int> get compressedByFamily {
    final out = <String, int>{};
    for (final f in files) {
      final dir = familyDirOf(f.path);
      if (dir == null) continue;
      out[dir] = (out[dir] ?? 0) + f.compressedBytes;
    }
    return out;
  }

  /// The families to drop, in D-60's order, until the set fits; empty when it fits already. When
  /// dropping every family of the order is not enough, all of them are listed (the set still
  /// does not fit and needs an owner decision).
  List<String> get dropPlan {
    var total = compressedBytes;
    final byFamily = compressedByFamily;
    final out = <String>[];
    for (final dir in notoDropOrder) {
      if (total <= budget) break;
      final size = byFamily[dir];
      if (size == null) continue;
      out.add(dir);
      total -= size;
    }
    return out;
  }

  /// A plain-text report.
  String format({required String source}) {
    final b = StringBuffer()
      ..writeln('Noto font budget (D-60) - $source')
      ..writeln();
    final byFamily = compressedByFamily;
    final raw = <String, int>{};
    for (final f in files) {
      final dir = familyDirOf(f.path) ?? '?';
      raw[dir] = (raw[dir] ?? 0) + f.rawBytes;
    }
    for (final dir in byFamily.keys.toList()..sort()) {
      b.writeln('  ${dir.padRight(22)} ${_kb(raw[dir]!).padLeft(10)} raw  ${_kb(byFamily[dir]!).padLeft(10)} compressed');
    }
    b
      ..writeln()
      ..writeln('  files: ${files.length}')
      ..writeln('  raw:        ${_mb(rawBytes)}')
      ..writeln('  compressed: ${_mb(compressedBytes)} of ${_mb(budget)} budget')
      ..writeln(withinBudget ? '  within budget' : '  OVER BUDGET: drop ${dropPlan.join(', then ')} (D-60 order)');
    return b.toString();
  }
}

/// The family directory (below `noto/`) of a Noto path, or null.
String? familyDirOf(String path) {
  final i = path.indexOf('noto/');
  if (i < 0) return null;
  final rest = path.substring(i + 5);
  final slash = rest.indexOf('/');
  return slash <= 0 ? null : rest.substring(0, slash);
}

String _kb(int bytes) => '${(bytes / 1024).toStringAsFixed(1)} KB';

String _mb(int bytes) => '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB ($bytes bytes)';

/// One entry of a zip central directory.
typedef ZipEntry = ({String name, int compressedBytes, int rawBytes});

/// The entries of the zip archive [bytes] (from its central directory; ZIP64 sizes supported).
List<ZipEntry> zipEntries(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  // End of central directory: signature 0x06054b50 within the last 64 KiB + 22 bytes.
  var eocd = -1;
  for (var i = bytes.length - 22; i >= 0 && i >= bytes.length - 22 - 0xFFFF; i--) {
    if (data.getUint32(i, Endian.little) == 0x06054b50) {
      eocd = i;
      break;
    }
  }
  if (eocd < 0) throw const FormatException('not a zip archive (no end of central directory)');
  var count = data.getUint16(eocd + 10, Endian.little);
  var offset = data.getUint32(eocd + 16, Endian.little);
  // ZIP64 end of central directory locator just before the EOCD.
  if ((offset == 0xFFFFFFFF || count == 0xFFFF) && eocd >= 20 && data.getUint32(eocd - 20, Endian.little) == 0x07064b50) {
    final z64 = data.getUint64(eocd - 12, Endian.little);
    count = data.getUint64(z64 + 32, Endian.little);
    offset = data.getUint64(z64 + 48, Endian.little);
  }
  final out = <ZipEntry>[];
  var p = offset;
  for (var i = 0; i < count; i++) {
    if (data.getUint32(p, Endian.little) != 0x02014b50) throw const FormatException('bad central directory entry');
    var compressed = data.getUint32(p + 20, Endian.little);
    var raw = data.getUint32(p + 24, Endian.little);
    final nameLength = data.getUint16(p + 28, Endian.little);
    final extraLength = data.getUint16(p + 30, Endian.little);
    final commentLength = data.getUint16(p + 32, Endian.little);
    final name = String.fromCharCodes(bytes, p + 46, p + 46 + nameLength);
    if (raw == 0xFFFFFFFF || compressed == 0xFFFFFFFF) {
      var e = p + 46 + nameLength;
      final end = e + extraLength;
      while (e + 4 <= end) {
        final id = data.getUint16(e, Endian.little), size = data.getUint16(e + 2, Endian.little);
        if (id == 0x0001) {
          var q = e + 4;
          if (raw == 0xFFFFFFFF) {
            raw = data.getUint64(q, Endian.little);
            q += 8;
          }
          if (compressed == 0xFFFFFFFF) compressed = data.getUint64(q, Endian.little);
          break;
        }
        e += 4 + size;
      }
    }
    out.add((name: name, compressedBytes: compressed, rawBytes: raw));
    p += 46 + nameLength + extraLength + commentLength;
  }
  return out;
}

/// The Noto files of the archive [bytes] (entries below [notoAssetMarker], directories skipped).
List<NotoFile> notoFilesOfArchive(Uint8List bytes) => [
      for (final e in zipEntries(bytes))
        if (e.name.contains(notoAssetMarker) && !e.name.endsWith('/'))
          (path: e.name.substring(e.name.indexOf(notoAssetMarker) + 'danaview_editor_fonts/'.length), rawBytes: e.rawBytes, compressedBytes: e.compressedBytes),
    ];

/// The deflated size of [bytes] (zlib level 6, raw deflate as in zip).
int deflatedSize(List<int> bytes) => ZLibCodec(raw: true, level: 6).encode(bytes).length;

/// The Noto files below [dir] (any depth; a path must contain `noto/<family>/`), deflated.
/// [packageLayout]: [dir] is the danaview_editor_fonts package itself (files under `noto/`).
List<NotoFile> notoFilesOfDirectory(Directory dir, {bool packageLayout = false}) {
  final out = <NotoFile>[];
  for (final f in dir.listSync(recursive: true, followLinks: false).whereType<File>()) {
    final rel = f.path.substring(dir.path.length).replaceAll(r'\', '/');
    final i = packageLayout ? rel.indexOf('/noto/') : rel.indexOf('/$notoAssetMarker');
    if (i < 0 || (packageLayout && i != 0)) continue;
    final path = rel.substring(packageLayout ? 1 : i + 1 + 'danaview_editor_fonts/'.length);
    final bytes = f.readAsBytesSync();
    out.add((path: path, rawBytes: bytes.length, compressedBytes: deflatedSize(bytes)));
  }
  return out;
}

Future<void> main(List<String> args) async {
  String? arg(String name) => args.where((a) => a.startsWith('--$name=')).map((a) => a.substring(name.length + 3)).firstOrNull;
  final budget = int.tryParse(arg('budget') ?? '') ?? notoBudgetBytes;
  final archive = arg('archive');
  final app = arg('app');
  final List<NotoFile> files;
  final String source;
  try {
    if (archive != null) {
      files = notoFilesOfArchive(File(archive).readAsBytesSync());
      source = 'archive ${archive.split('/').last} (zip compressed sizes)';
    } else if (app != null) {
      files = notoFilesOfDirectory(Directory(app));
      source = 'build ${app.split('/').where((s) => s.isNotEmpty).last} (deflate level 6)';
    } else {
      final package = Directory('${File.fromUri(Platform.script).parent.parent.parent.path}/danaview_editor_fonts');
      files = notoFilesOfDirectory(package, packageLayout: true);
      source = 'package danaview_editor_fonts/noto (estimate, deflate level 6)';
    }
  } on Object catch (e) {
    stderr.writeln('measure_font_budget: ${e.runtimeType}');
    exitCode = 2;
    return;
  }
  if (files.isEmpty) {
    stderr.writeln('measure_font_budget: no Noto files found');
    exitCode = 2;
    return;
  }
  final report = NotoBudgetReport(files, budget: budget);
  stdout.write(report.format(source: source));
  exitCode = report.withinBudget ? 0 : 1;
}
