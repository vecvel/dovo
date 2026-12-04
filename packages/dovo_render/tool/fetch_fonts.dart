// OWNER: UX-30
// EXTENDED: AIS-22 (the Noto script families of D-60 in noto/<dir>/, FONTS.md, and the generated
// scripts and weights tables of FontCatalog v2; AI_STUDIO_PLAN AIS-22)
//
// Fetches the curated content fonts (ARCH §17.8, D-30) into fonts/<dir>/ and the Noto script
// families (D-60) into noto/<dir>/, and regenerates the GENERATED font section of pubspec.yaml and
// lib/src/fonts/bundled_fonts.g.dart from the files present.
//
//   dart run tool/fetch_fonts.dart                      # download missing families, then regenerate
//   dart run tool/fetch_fonts.dart --ref=<commit>       # pin another google/fonts commit
//   dart run tool/fetch_fonts.dart --noto-ref=<commit>  # pin another notofonts.github.io commit
//   dart run tool/fetch_fonts.dart --offline            # only regenerate from what is in fonts/, noto/
//
// Noto (AIS-22, D-60, owner decision Q-A7 option a): the static unhinted Regular and Bold TTF of each
// family listed in [notoManifest], from the official Noto project repository
// github.com/notofonts/notofonts.github.io at the pinned commit [_notoRef]
// (`fonts/<Family>/unhinted/ttf/`), plus the project's OFL-1.1 text (`fonts/LICENSE`) as each
// family's OFL.txt. Unhinted files: Flutter's renderers do not use TrueType hinting on iOS or
// Android, and the unhinted files are the smaller ones. Their provenance (upstream path, commit,
// font version, byte size and SHA-256 of every file) is written to FONTS.md between its GENERATED
// markers; fonts/SOURCES.json stays the record of the curated set. CJK is not bundled (system
// fonts, D-60 option a).
//
// Downloading third-party files needs the owner's approval (given 2026-10-15, FIX-FONTS-BUNDLE).
// Sources are the google/fonts repository at a pinned commit ([_ref]; OFL-1.1, each family's
// OFL.txt is fetched with it). Paths verified against that commit on 2026-10-15; a 404 stops the
// run without touching pubspec.yaml. Every run rewrites fonts/SOURCES.json (provenance: source
// URL, commit, font version from the name table, byte size and sha256 of every file in fonts/).
// Most families there ship as variable fonts (`Family[wght].ttf`); they are declared at weights
// 400 and 700. Flutter (3.44) sets the wght axis from `TextStyle.fontWeight` for a variable
// face, so w700 renders exactly as `FontVariation('wght', 700)` and no explicit variation is
// needed; dovo_video/test/panels/text/content_fonts_golden_test.dart checks this (FIX-FONTS-
// BUNDLE, 2026-10-15). Variable files are renamed `-VF` on download (see [localFontName]).
//
// File naming understood by the generator (in fonts/<dir>/):
//   *-Regular.ttf (400), *-Bold.ttf (700), *-Italic.ttf (400 italic), *-BoldItalic.ttf
//   (700 italic), *-VF.ttf (variable, fetched as *[wght].ttf / *[opsz,wght].ttf: 400 and 700),
//   *-Italic-VF.ttf (variable italic: 400 and 700 italic). OFL.txt is declared as an asset.

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'font_tables.dart';

/// The google/fonts commit the files are fetched from (main on 2026-10-14).
const String _ref = '67bc647ce1910e92f461bcc82aae30f21d21a9cc';

String _base(String ref) => 'https://raw.githubusercontent.com/google/fonts/$ref/ofl';

/// dir (below fonts/) -> (family, files to fetch from google/fonts `ofl/<dir>/`).
const Map<String, (String, List<String>)> _manifest = {
  'figtree': ('Figtree', []), // bundled from dovo_ui_kit (same OFL files)
  'inter': ('Inter', ['Inter[opsz,wght].ttf', 'Inter-Italic[opsz,wght].ttf']),
  'montserrat': ('Montserrat', ['Montserrat[wght].ttf', 'Montserrat-Italic[wght].ttf']),
  'oswald': ('Oswald', ['Oswald[wght].ttf']),
  'bebasneue': ('Bebas Neue', ['BebasNeue-Regular.ttf']),
  'playfairdisplay': ('Playfair Display', ['PlayfairDisplay[wght].ttf', 'PlayfairDisplay-Italic[wght].ttf']),
  'lora': ('Lora', ['Lora[wght].ttf', 'Lora-Italic[wght].ttf']),
  'caveat': ('Caveat', ['Caveat[wght].ttf']),
  'pacifico': ('Pacifico', ['Pacifico-Regular.ttf']),
  'jetbrainsmono': ('JetBrains Mono', ['JetBrainsMono[wght].ttf', 'JetBrainsMono-Italic[wght].ttf']),
};

/// The notofonts.github.io commit the Noto files are fetched from (main on 2026-11-22).
const String _notoRef = 'c6f674cf56243b4c0b650134a9020e047eab702e';

String _notoBase(String ref) => 'https://raw.githubusercontent.com/notofonts/notofonts.github.io/$ref/fonts';

/// The Noto families of D-60: dir (below noto/) -> (family, stable id). Upstream names are the
/// family without spaces (`Noto Sans Arabic` -> `NotoSansArabic-Regular.ttf`). Drop order when the
/// size budget is exceeded: Naskh, then Sinhala (D-60).
const Map<String, (String, String)> notoManifest = {
  'notosansarabic': ('Noto Sans Arabic', 'noto-sans-arabic'),
  'notonaskharabic': ('Noto Naskh Arabic', 'noto-naskh-arabic'),
  'notosanshebrew': ('Noto Sans Hebrew', 'noto-sans-hebrew'),
  'notosansdevanagari': ('Noto Sans Devanagari', 'noto-sans-devanagari'),
  'notosansbengali': ('Noto Sans Bengali', 'noto-sans-bengali'),
  'notosansgurmukhi': ('Noto Sans Gurmukhi', 'noto-sans-gurmukhi'),
  'notosansgujarati': ('Noto Sans Gujarati', 'noto-sans-gujarati'),
  'notosanstamil': ('Noto Sans Tamil', 'noto-sans-tamil'),
  'notosanstelugu': ('Noto Sans Telugu', 'noto-sans-telugu'),
  'notosanskannada': ('Noto Sans Kannada', 'noto-sans-kannada'),
  'notosansmalayalam': ('Noto Sans Malayalam', 'noto-sans-malayalam'),
  'notosanssinhala': ('Noto Sans Sinhala', 'noto-sans-sinhala'),
  'notosansthai': ('Noto Sans Thai', 'noto-sans-thai'),
};

/// The upstream file names of a Noto family (Regular and Bold).
List<String> notoFiles(String family) {
  final base = family.replaceAll(' ', '');
  return ['$base-Regular.ttf', '$base-Bold.ttf'];
}

/// dir -> stable content-font id (lib/src/fonts/content_fonts.dart).
const Map<String, String> _ids = {
  'figtree': 'figtree',
  'inter': 'inter',
  'montserrat': 'montserrat',
  'oswald': 'oswald',
  'bebasneue': 'bebas',
  'playfairdisplay': 'playfair',
  'lora': 'lora',
  'caveat': 'caveat',
  'pacifico': 'pacifico',
  'jetbrainsmono': 'jetbrains',
};

Future<void> main(List<String> args) async {
  final root = File.fromUri(Platform.script).parent.parent;
  final offline = args.contains('--offline');
  final refArg = args.where((a) => a.startsWith('--ref=')).map((a) => a.substring(6)).firstOrNull;
  final ref = refArg ?? _ref;
  final notoRef = args.where((a) => a.startsWith('--noto-ref=')).map((a) => a.substring(11)).firstOrNull ?? _notoRef;
  if (!offline) {
    await _fetch(root, ref);
    await _fetchNoto(root, notoRef);
  }
  final section = generate(root);
  _writePubspec(root, section.pubspec);
  File('${root.path}/lib/src/fonts/bundled_fonts.g.dart').writeAsStringSync(section.bundled);
  _writeSources(root, offline ? null : ref);
  _writeNotoRecord(root, offline ? null : notoRef);
  stdout.writeln('Bundled: ${section.ids.join(', ')}');
}

/// Downloads the Noto families of [notoManifest] that are not in noto/ yet (AIS-22, D-60).
Future<void> _fetchNoto(Directory root, String ref) async {
  final client = HttpClient();
  try {
    for (final MapEntry(key: dir, value: (family, _)) in notoManifest.entries) {
      final out = Directory('${root.path}/noto/$dir')..createSync(recursive: true);
      final base = family.replaceAll(' ', '');
      final wanted = {
        for (final f in notoFiles(family)) f: Uri.parse('${_notoBase(ref)}/$base/unhinted/ttf/$f'),
        'OFL.txt': Uri.parse('${_notoBase(ref)}/LICENSE'),
      };
      for (final MapEntry(key: name, value: url) in wanted.entries) {
        final target = File('${out.path}/$name');
        if (target.existsSync()) continue;
        final response = await (await client.getUrl(url)).close();
        if (response.statusCode != 200) throw HttpException('HTTP ${response.statusCode} for $url', uri: url);
        var bytes = await response.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
        if (name.endsWith('.txt')) bytes = normalizeLineEndings(bytes);
        target.writeAsBytesSync(bytes);
        stdout.writeln('fetched noto/$dir/$name (${bytes.length} bytes)');
      }
    }
  } finally {
    client.close();
  }
}

/// The upstream path (below the notofonts.github.io repository root) of a file in noto/[dir].
String notoUpstreamPath(String dir, String name) {
  if (name == 'OFL.txt') return 'fonts/LICENSE';
  final base = notoManifest[dir]!.$1.replaceAll(' ', '');
  return 'fonts/$base/unhinted/ttf/$name';
}

const String _notoBegin = '<!-- BEGIN GENERATED (tool/fetch_fonts.dart) -->';
const String _notoEnd = '<!-- END GENERATED -->';

/// Rewrites the GENERATED part of FONTS.md: one row per file below noto/ (provenance of the Noto
/// set). The commit of an earlier run is kept on an offline run ([ref] null).
void _writeNotoRecord(Directory root, String? ref) {
  final file = File('${root.path}/FONTS.md');
  final text = file.existsSync() ? file.readAsStringSync() : '$_notoBegin\n$_notoEnd\n';
  final a = text.indexOf(_notoBegin), b = text.indexOf(_notoEnd);
  if (a < 0 || b < a) throw StateError('FONTS.md has no GENERATED markers');
  final previousRef = RegExp(r'Upstream commit: `([0-9a-f]{40})`').firstMatch(text.substring(a, b))?.group(1);
  final commit = ref ?? previousRef ?? _notoRef;
  final rows = <String>[];
  var total = 0;
  for (final dir in notoManifest.keys) {
    final d = Directory('${root.path}/noto/$dir');
    if (!d.existsSync()) continue;
    final names = d.listSync().whereType<File>().map((f) => f.uri.pathSegments.last).toList()..sort();
    for (final name in names) {
      final bytes = File('${d.path}/$name').readAsBytesSync();
      total += bytes.length;
      final version = name.endsWith('.ttf') ? fontVersionOf(bytes) ?? '' : '';
      rows.add(
          '| `noto/$dir/$name` | `${notoUpstreamPath(dir, name)}` | $version | ${bytes.length} | `${sha256.convert(bytes)}` |');
    }
  }
  final generated = StringBuffer()
    ..writeln(_notoBegin)
    ..writeln()
    ..writeln('Upstream: https://github.com/notofonts/notofonts.github.io (the Noto project, OFL-1.1)  ')
    ..writeln('Upstream commit: `$commit`  ')
    ..writeln('Files: ${rows.length}, $total bytes (uncompressed)')
    ..writeln()
    ..writeln('| File | Upstream path | Font version | Bytes | SHA-256 |')
    ..writeln('|---|---|---|---|---|');
  for (final r in rows) {
    generated.writeln(r);
  }
  generated
    ..writeln()
    ..write(_notoEnd);
  file.writeAsStringSync('${text.substring(0, a)}$generated${text.substring(b + _notoEnd.length)}');
  stdout.writeln('FONTS.md: ${rows.length} files, $total bytes');
}

Future<void> _fetch(Directory root, String ref) async {
  final client = HttpClient();
  try {
    for (final MapEntry(key: dir, value: (_, files)) in _manifest.entries) {
      if (files.isEmpty) continue;
      final out = Directory('${root.path}/fonts/$dir')..createSync(recursive: true);
      for (final name in [...files, 'OFL.txt']) {
        final target = File('${out.path}/${localFontName(name)}');
        if (target.existsSync()) continue;
        final url = Uri.parse('${_base(ref)}/$dir/${Uri.encodeComponent(name)}');
        final request = await client.getUrl(url);
        final response = await request.close();
        if (response.statusCode != 200) {
          throw HttpException('HTTP ${response.statusCode} for $url', uri: url);
        }
        var bytes = await response.fold<List<int>>(<int>[], (a, b) => a..addAll(b));
        // google/fonts ships some OFL.txt files with CRLF (oswald at [_ref]); the repository
        // stores text with LF (.gitattributes `* text=auto eol=lf`), so a checkout would not
        // match the recorded size and sha256. Text is stored as checked out (FIX-TESTS-R6).
        if (name.endsWith('.txt')) bytes = normalizeLineEndings(bytes);
        target.writeAsBytesSync(bytes);
        stdout.writeln('fetched $dir/$name -> ${localFontName(name)} (${bytes.length} bytes)');
      }
    }
  } finally {
    client.close();
  }
}

/// [bytes] with every CRLF (and lone CR) turned into LF, as git checks text files out here.
List<int> normalizeLineEndings(List<int> bytes) {
  final out = <int>[];
  for (var i = 0; i < bytes.length; i++) {
    if (bytes[i] == 0x0D) {
      out.add(0x0A);
      if (i + 1 < bytes.length && bytes[i + 1] == 0x0A) i++;
    } else {
      out.add(bytes[i]);
    }
  }
  return out;
}

/// The generated pubspec section and bundled-id file for the files present under [root]/fonts and
/// [root]/noto.
({String pubspec, String bundled, List<String> ids}) generate(Directory root) {
  final assets = <String>[];
  final fonts = StringBuffer();
  final ids = <String>[];
  final scripts = <String, List<String>>{};
  final weights = <String, List<int>>{};
  final sources = [
    for (final MapEntry(key: dir, value: (family, _)) in _manifest.entries) ('fonts', dir, family, _ids[dir]!),
    for (final MapEntry(key: dir, value: (family, id)) in notoManifest.entries) ('noto', dir, family, id),
  ];
  for (final (folder, dir, family, id) in sources) {
    final d = Directory('${root.path}/$folder/$dir');
    if (!d.existsSync()) continue;
    final names = d.listSync().whereType<File>().map((f) => f.uri.pathSegments.last).toList()..sort();
    final styles = <(int, bool, String)>[];
    for (final name in names) {
      if (!name.endsWith('.ttf') && !name.endsWith('.otf')) continue;
      for (final (weight, italic) in _stylesOf(name)) {
        styles.add((weight, italic, name));
      }
    }
    // Regular before italic, light before bold.
    styles.sort((a, b) => a.$2 != b.$2 ? (a.$2 ? 1 : -1) : a.$1.compareTo(b.$1));
    final entries = [
      for (final (weight, italic, name) in styles)
        '        - asset: $folder/$dir/$name\n          weight: $weight${italic ? '\n          style: italic' : ''}',
    ];
    if (entries.isEmpty || !names.contains('OFL.txt')) continue;
    ids.add(id);
    assets.add('    - $folder/$dir/OFL.txt');
    fonts.writeln('    - family: $family\n      fonts:\n${entries.join('\n')}');
    // Scripts of the upright regular face (the first upright file), weights of the upright faces.
    final upright = styles.where((s) => !s.$2).toList();
    final first = (upright.isEmpty ? styles : upright).first.$3;
    scripts[id] = scriptsOf(File('${d.path}/$first').readAsBytesSync());
    weights[id] = {for (final s in upright) s.$1}.toList()..sort();
  }
  final pubspec = '  assets:\n${assets.join('\n')}\n  fonts:\n${fonts.toString().trimRight()}';
  String list(Iterable<Object> xs) => '[${xs.map((x) => x is String ? "'$x'" : '$x').join(', ')}]';
  final bundled = StringBuffer()
    ..write('// OWNER: UX-30\n'
        '// EXTENDED: AIS-22 (Noto ids, scripts and weights tables)\n'
        '// GENERATED by tool/fetch_fonts.dart from the files in fonts/ and noto/. Do not edit by hand.\n\n'
        '/// Ids of the content-font families whose files are in this bundle.\n'
        'const Set<String> bundledContentFontIds = {${ids.map((i) => "'$i'").join(', ')}};\n\n'
        '/// Scripts (`FontScript` names of the dovo_video core) each bundled family supports, read from\n'
        '/// the `cmap` of its upright regular file (tool/font_tables.dart).\n'
        'const Map<String, List<String>> bundledFontScripts = {\n');
  for (final id in ids) {
    bundled.write("  '$id': ${list(scripts[id]!)},\n");
  }
  bundled.write('};\n\n/// Upright weights each bundled family declares (italic faces follow the same weights).\n'
      'const Map<String, List<int>> bundledFontWeights = {\n');
  for (final id in ids) {
    bundled.write("  '$id': ${list(weights[id]!)},\n");
  }
  bundled.write('};\n');
  return (pubspec: pubspec, bundled: bundled.toString(), ids: ids);
}

/// The bundle's name of a google/fonts file: the axis tag of a variable font becomes `-VF`
/// (`Inter[opsz,wght].ttf` -> `Inter-VF.ttf`), because Flutter's asset keys do not survive
/// `[` `]` `,` in file names (the built asset is stored URL-encoded and then cannot be loaded).
String localFontName(String remote) => remote.replaceAll(RegExp(r'\[[^\]]*\]'), '-VF');

/// (weight, italic) declarations of a font file by its name.
List<(int, bool)> _stylesOf(String name) {
  final variable = name.contains('-VF.');
  final italic = name.contains('Italic');
  if (variable) return [(400, italic), (700, italic)];
  if (name.contains('-BoldItalic')) return [(700, true)];
  if (name.contains('-Bold')) return [(700, false)];
  if (name.contains('-Italic')) return [(400, true)];
  if (name.contains('-Regular')) return [(400, false)];
  return const [];
}

void _writePubspec(Directory root, String section) {
  final file = File('${root.path}/pubspec.yaml');
  final text = file.readAsStringSync();
  const begin = '  # BEGIN GENERATED FONTS (tool/fetch_fonts.dart)\n';
  const end = '  # END GENERATED FONTS';
  final a = text.indexOf(begin);
  final b = text.indexOf(end);
  if (a < 0 || b < a) throw StateError('pubspec.yaml has no GENERATED FONTS markers');
  file.writeAsStringSync('${text.substring(0, a + begin.length)}$section\n${text.substring(b)}');
}

/// Rewrites fonts/SOURCES.json: one record per file below fonts/ (provenance of the bundle).
/// Files fetched by an earlier run keep their recorded source and commit; [ref] is the commit of
/// files with no record yet (null on an offline run: they are recorded without a source).
void _writeSources(Directory root, String? ref) {
  final file = File('${root.path}/fonts/SOURCES.json');
  final previous = <String, Map<String, Object?>>{};
  if (file.existsSync()) {
    final old = json.decode(file.readAsStringSync()) as Map<String, Object?>;
    for (final f in (old['files']! as List<Object?>).cast<Map<String, Object?>>()) {
      previous[f['path']! as String] = f;
    }
  }
  final records = <Map<String, Object?>>[];
  for (final MapEntry(key: dir, value: (family, fetched)) in _manifest.entries) {
    final d = Directory('${root.path}/fonts/$dir');
    if (!d.existsSync()) continue;
    final names = d.listSync().whereType<File>().map((f) => f.uri.pathSegments.last).toList()..sort();
    for (final name in names) {
      final bytes = File('${d.path}/$name').readAsBytesSync();
      final path = '$dir/$name';
      final old = previous[path];
      final String? source;
      final String? commit;
      if (fetched.isEmpty) {
        source = 'dovo_ui_kit (same files as the UI font; google/fonts ofl/figtree)';
        commit = null;
      } else if (old != null && old['sha256'] == sha256.convert(bytes).toString()) {
        source = old['source'] as String?;
        commit = old['commit'] as String?;
      } else {
        final remote = [...fetched, 'OFL.txt'].where((r) => localFontName(r) == name).firstOrNull;
        commit = remote == null ? null : ref;
        source = remote == null || ref == null ? null : '${_base(ref)}/$dir/${Uri.encodeComponent(remote)}';
      }
      records.add({
        'path': path,
        'family': family,
        if (source != null) 'source': source,
        if (commit != null) 'commit': commit,
        if (name.endsWith('.ttf') || name.endsWith('.otf')) 'fontVersion': fontVersionOf(bytes),
        'bytes': bytes.length,
        'sha256': sha256.convert(bytes).toString(),
      });
    }
  }
  final total = records.fold<int>(0, (a, r) => a + (r['bytes']! as int));
  const encoder = JsonEncoder.withIndent('  ');
  file.writeAsStringSync('${encoder.convert({
        'licence': 'OFL-1.1 (each family directory holds its OFL.txt)',
        'totalBytes': total,
        'files': records,
      })}\n');
  stdout.writeln('fonts/SOURCES.json: ${records.length} files, $total bytes');
}

/// The version string (name id 5) of a TrueType/OpenType font, or null when it has none.
String? fontVersionOf(Uint8List bytes) {
  final data = ByteData.sublistView(bytes);
  final numTables = data.getUint16(4);
  for (var i = 0; i < numTables; i++) {
    final rec = 12 + 16 * i;
    if (String.fromCharCodes(bytes, rec, rec + 4) != 'name') continue;
    final table = data.getUint32(rec + 8);
    final count = data.getUint16(table + 2);
    final strings = table + data.getUint16(table + 4);
    for (var j = 0; j < count; j++) {
      final r = table + 6 + 12 * j;
      final platform = data.getUint16(r);
      final nameId = data.getUint16(r + 6);
      if (nameId != 5) continue;
      final length = data.getUint16(r + 8);
      final offset = strings + data.getUint16(r + 10);
      if (platform == 3 || platform == 0) {
        return String.fromCharCodes([
          for (var k = 0; k < length; k += 2) data.getUint16(offset + k),
        ]);
      }
      if (platform == 1) return String.fromCharCodes(bytes, offset, offset + length);
    }
  }
  return null;
}
