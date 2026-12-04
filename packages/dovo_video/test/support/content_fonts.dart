// The content fonts in tests: only Figtree ships in the app; the other families download on demand.
// Tests that draw them register every family the way the app does once a family is downloaded
// (`registerContentFontFiles`, one FontLoader per family), from Figtree's asset files and the
// byte-identical test copies of the downloaded families in dovo_render/test_fixtures/fonts/catalog.

import 'dart:io';

import 'package:dovo_render/fonts.dart';
import 'package:dovo_video/src/editor/text/content_font_store.dart' show registerContentFontFiles;
import 'package:dovo_video/src/editor/text/font_catalog.dart';

/// The file of [name] of [family]: Figtree's asset, or the test copy of a downloaded family.
File contentFontFile(ContentFontFamily family, String name) => family.isBundled
    ? File('../dovo_render/fonts/${family.dir}/$name')
    : File('../dovo_render/test_fixtures/fonts/catalog/${family.folder}/${family.dir}/$name');

/// The file names of [family], upright first (Figtree's two files for the shipped family).
List<String> contentFontFileNames(ContentFontFamily family) =>
    family.isBundled ? const ['Figtree-Regular.ttf', 'Figtree-Bold.ttf'] : [for (final f in family.files) f.name];

bool _loaded = false;

/// Registers every family of the catalog under its packaged family (once).
Future<void> loadAllContentFonts() async {
  if (_loaded) return;
  for (final f in allContentFontFamilies) {
    await registerContentFontFiles(f.packagedFamily, [for (final n in contentFontFileNames(f)) contentFontFile(f, n).readAsBytesSync()]);
  }
  _loaded = true;
}

/// A catalog with every family ready (as on a device that downloaded them all).
final FontCatalog allContentFontsReady = FontCatalog(ready: {for (final f in allContentFontFamilies) f.id});
