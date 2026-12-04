// The content-font catalog (content_fonts.dart): only Figtree ships; every other family downloads
// from a pinned upstream URL, and each entry's size and SHA-256 equal the file the app bundled
// before (kept in test_fixtures/fonts/catalog for these checks), so a download is byte-identical.

import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dovo_render/fonts.dart';
import 'package:flutter_test/flutter_test.dart';

String _fixture(ContentFontFamily f, ContentFontFile file) => 'test_fixtures/fonts/catalog/${f.folder}/${f.dir}/${file.name}';

void main() {
  test('only Figtree ships in the app, and it is the default', () {
    expect(bundledContentFontIds, {defaultContentFontId});
    expect(defaultContentFontId, 'figtree');
    for (final name in ['Figtree-Regular.ttf', 'Figtree-Bold.ttf']) {
      expect(File('fonts/figtree/$name').existsSync(), isTrue, reason: name);
    }
    final pubspec = File('pubspec.yaml').readAsStringSync();
    expect(RegExp(r'asset: \S+\.ttf').allMatches(pubspec).map((m) => m.group(0)), [
      'asset: fonts/figtree/Figtree-Regular.ttf',
      'asset: fonts/figtree/Figtree-Bold.ttf',
    ]);
  });

  test('no font file of a downloaded family is left in the app assets', () {
    final shipped = [
      for (final dir in ['fonts', 'noto'])
        for (final e in Directory(dir).listSync(recursive: true))
          if (e is File && e.path.endsWith('.ttf')) e.path,
    ]..sort();
    expect(shipped, ['fonts/figtree/Figtree-Bold.ttf', 'fonts/figtree/Figtree-Regular.ttf']);
  });

  test('every downloadable file matches the file it replaced (size and SHA-256)', () {
    var files = 0;
    for (final f in allContentFontFamilies) {
      if (f.isBundled) continue;
      expect(f.files, isNotEmpty, reason: f.id);
      for (final file in f.files) {
        final local = File(_fixture(f, file));
        expect(local.existsSync(), isTrue, reason: local.path);
        expect(local.lengthSync(), file.bytes, reason: local.path);
        expect(sha256.convert(local.readAsBytesSync()).toString(), file.sha256, reason: local.path);
        files++;
      }
    }
    expect(files, 40);
  });

  test('URLs are https downloads from the foundries\' repositories at a pinned commit', () {
    final pinned = RegExp(r'^https://raw\.githubusercontent\.com/(google/fonts|notofonts/notofonts\.github\.io)/[0-9a-f]{40}/');
    for (final f in allContentFontFamilies) {
      for (final file in f.files) {
        expect(pinned.hasMatch(file.url), isTrue, reason: file.url);
        expect(file.sha256, matches(RegExp(r'^[0-9a-f]{64}$')), reason: file.name);
      }
    }
  });

  test('ids, dirs and file names are unique', () {
    final ids = [for (final f in allContentFontFamilies) f.id];
    expect(ids.toSet(), hasLength(ids.length));
    final dirs = [for (final f in allContentFontFamilies) f.dir];
    expect(dirs.toSet(), hasLength(dirs.length));
    for (final f in allContentFontFamilies) {
      final names = [for (final file in f.files) file.name];
      expect(names.toSet(), hasLength(names.length), reason: f.id);
    }
  });

  test('the licence of every family stays in the app, downloaded or not', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    for (final f in allContentFontFamilies) {
      final path = f.licenseAsset.replaceFirst('packages/$contentFontsPackage/', '');
      expect(File(path).existsSync(), isTrue, reason: path);
      expect(pubspec, contains('- $path'), reason: path);
      expect(File(path).readAsStringSync(), contains('SIL OPEN FONT LICENSE'), reason: path);
    }
  });

  test('download sizes add up per family', () {
    final pacifico = allContentFontFamilies.firstWhere((f) => f.id == 'pacifico');
    expect(pacifico.downloadBytes, 329380);
    expect(allContentFontFamilies.firstWhere((f) => f.id == 'figtree').downloadBytes, 0);
  });
}
