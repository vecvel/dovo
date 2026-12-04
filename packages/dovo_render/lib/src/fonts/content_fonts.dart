// OWNER: UX-30
// EXTENDED: AIS-22 (the Noto script families of D-60, per-family scripts and weights, the bundled
// fallback chain; AI_STUDIO_PLAN AIS-22)
//
// The curated content-font set (ARCH §17.8, D-30): stable ids (stored in projects as
// `TextStyleSpec.fontFamily` / subtitle styles), family names, which styles each family has, and
// where its files and OFL text live in this package. The editor's FontCatalog (dovo_video,
// UX-30) builds on this list; [bundledContentFontIds] says which families are in the bundle.
//
// AIS-22 (D-60): [notoFontFamilies] are the bundled Noto script families (files in noto/<dir>/,
// provenance in FONTS.md). They are content fonts too (pickable by id), and
// [contentFallbackFamilyIds] is the fixed order FontCatalog v2's `fallbackChain()` injects into
// every text layout ahead of the system fallback, so Arabic, Hebrew, Indic and Thai text looks the
// same on every device. [ContentFontFamily.scripts] and [ContentFontFamily.weights] come from the
// generated tables of bundled_fonts.g.dart. The OFL entries of the Noto families for the licences
// screen are registered by AIS-37 (each family's [ContentFontFamily.licenseAsset]).

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'bundled_fonts.g.dart';

/// The package name content-font families are registered under.
const String contentFontsPackage = 'dovo_render';

/// The look of a family, used to group and describe it in the font picker (ARCH §17.8, D-30).
enum ContentFontCategory {
  /// Sans serif.
  sans,

  /// Serif.
  serif,

  /// Condensed display face.
  display,

  /// Handwriting / script.
  handwriting,

  /// Monospaced.
  mono,
}

/// One family of the curated set (ARCH §17.8, D-30).
@immutable
final class ContentFontFamily {
  /// Creates a family entry.
  const ContentFontFamily({
    required this.id,
    required this.family,
    required this.category,
    required this.dir,
    this.hasBold = true,
    this.hasItalic = true,
    this.folder = 'fonts',
  });

  /// Stable id stored in projects (lowercase, never changes once shipped).
  final String id;

  /// The family name as declared in this package's pubspec ("Playfair Display").
  final String family;

  /// The look of the family.
  final ContentFontCategory category;

  /// Directory of the family's files below `fonts/`.
  final String dir;

  /// Whether the family has a bold weight (otherwise bold is synthesized).
  final bool hasBold;

  /// Whether the family has an italic style (otherwise italic is synthesized).
  final bool hasItalic;

  /// Top-level asset folder of the family's directory: `fonts` (curated set) or `noto` (D-60).
  final String folder;

  /// The family name Flutter resolves for this package's font
  /// (`packages/dovo_render/<family>`).
  String get packagedFamily => 'packages/$contentFontsPackage/$family';

  /// Asset key of the family's OFL text.
  String get licenseAsset => 'packages/$contentFontsPackage/$folder/$dir/OFL.txt';

  /// Whether the family's files are in this bundle.
  bool get isBundled => bundledContentFontIds.contains(id);

  /// Whether this is one of the Noto script families of D-60.
  bool get isNoto => folder == 'noto';

  /// The scripts the bundled files support (`FontScript` names of the dovo_video core, from the
  /// generated table); empty when the family is not bundled.
  List<String> get scripts => bundledFontScripts[id] ?? const [];

  /// The upright weights the bundled files declare; empty when the family is not bundled.
  List<int> get weights => bundledFontWeights[id] ?? const [];

  @override
  bool operator ==(Object other) => other is ContentFontFamily && other.id == id;

  @override
  int get hashCode => id.hashCode;

  @override
  String toString() => 'ContentFontFamily($id, $family)';
}

/// The id of the default content font (Figtree, matching `TextStyleSpec`'s default).
const String defaultContentFontId = 'figtree';

/// The ten curated families in picker order (ARCH §17.8).
const List<ContentFontFamily> contentFontFamilies = [
  ContentFontFamily(id: 'figtree', family: 'Figtree', category: ContentFontCategory.sans, dir: 'figtree'),
  ContentFontFamily(id: 'inter', family: 'Inter', category: ContentFontCategory.sans, dir: 'inter'),
  ContentFontFamily(id: 'montserrat', family: 'Montserrat', category: ContentFontCategory.sans, dir: 'montserrat'),
  ContentFontFamily(id: 'oswald', family: 'Oswald', category: ContentFontCategory.display, dir: 'oswald', hasItalic: false),
  ContentFontFamily(
      id: 'bebas', family: 'Bebas Neue', category: ContentFontCategory.display, dir: 'bebasneue', hasBold: false, hasItalic: false),
  ContentFontFamily(id: 'playfair', family: 'Playfair Display', category: ContentFontCategory.serif, dir: 'playfairdisplay'),
  ContentFontFamily(id: 'lora', family: 'Lora', category: ContentFontCategory.serif, dir: 'lora'),
  ContentFontFamily(id: 'caveat', family: 'Caveat', category: ContentFontCategory.handwriting, dir: 'caveat', hasItalic: false),
  ContentFontFamily(
      id: 'pacifico', family: 'Pacifico', category: ContentFontCategory.handwriting, dir: 'pacifico', hasBold: false, hasItalic: false),
  ContentFontFamily(id: 'jetbrains', family: 'JetBrains Mono', category: ContentFontCategory.mono, dir: 'jetbrainsmono'),
];

/// The Noto script families of D-60 (OFL-1.1, Regular and Bold, from the Noto project; see
/// FONTS.md). Ids never change once shipped.
const List<ContentFontFamily> notoFontFamilies = [
  ContentFontFamily(
      id: 'noto-sans-arabic', family: 'Noto Sans Arabic', category: ContentFontCategory.sans, dir: 'notosansarabic', hasItalic: false, folder: 'noto'),
  ContentFontFamily(
      id: 'noto-naskh-arabic', family: 'Noto Naskh Arabic', category: ContentFontCategory.serif, dir: 'notonaskharabic', hasItalic: false, folder: 'noto'),
  ContentFontFamily(
      id: 'noto-sans-hebrew', family: 'Noto Sans Hebrew', category: ContentFontCategory.sans, dir: 'notosanshebrew', hasItalic: false, folder: 'noto'),
  ContentFontFamily(
      id: 'noto-sans-devanagari', family: 'Noto Sans Devanagari', category: ContentFontCategory.sans, dir: 'notosansdevanagari', hasItalic: false, folder: 'noto'),
  ContentFontFamily(
      id: 'noto-sans-bengali', family: 'Noto Sans Bengali', category: ContentFontCategory.sans, dir: 'notosansbengali', hasItalic: false, folder: 'noto'),
  ContentFontFamily(
      id: 'noto-sans-gurmukhi', family: 'Noto Sans Gurmukhi', category: ContentFontCategory.sans, dir: 'notosansgurmukhi', hasItalic: false, folder: 'noto'),
  ContentFontFamily(
      id: 'noto-sans-gujarati', family: 'Noto Sans Gujarati', category: ContentFontCategory.sans, dir: 'notosansgujarati', hasItalic: false, folder: 'noto'),
  ContentFontFamily(
      id: 'noto-sans-tamil', family: 'Noto Sans Tamil', category: ContentFontCategory.sans, dir: 'notosanstamil', hasItalic: false, folder: 'noto'),
  ContentFontFamily(
      id: 'noto-sans-telugu', family: 'Noto Sans Telugu', category: ContentFontCategory.sans, dir: 'notosanstelugu', hasItalic: false, folder: 'noto'),
  ContentFontFamily(
      id: 'noto-sans-kannada', family: 'Noto Sans Kannada', category: ContentFontCategory.sans, dir: 'notosanskannada', hasItalic: false, folder: 'noto'),
  ContentFontFamily(
      id: 'noto-sans-malayalam', family: 'Noto Sans Malayalam', category: ContentFontCategory.sans, dir: 'notosansmalayalam', hasItalic: false, folder: 'noto'),
  ContentFontFamily(
      id: 'noto-sans-sinhala', family: 'Noto Sans Sinhala', category: ContentFontCategory.sans, dir: 'notosanssinhala', hasItalic: false, folder: 'noto'),
  ContentFontFamily(
      id: 'noto-sans-thai', family: 'Noto Sans Thai', category: ContentFontCategory.sans, dir: 'notosansthai', hasItalic: false, folder: 'noto'),
];

/// The bundled fallback chain of D-56/D-60, in order (ids): Inter (Greek, Cyrillic, Vietnamese),
/// then the Noto Sans families for Arabic, Hebrew, Devanagari, Bengali, Gurmukhi, Gujarati, Tamil,
/// Telugu, Kannada, Malayalam, Sinhala and Thai. The system fallback follows (CJK, emoji, the rest).
/// Noto Naskh Arabic is pickable but not in the chain (Noto Sans Arabic covers Arabic).
const List<String> contentFallbackFamilyIds = [
  'inter',
  'noto-sans-arabic',
  'noto-sans-hebrew',
  'noto-sans-devanagari',
  'noto-sans-bengali',
  'noto-sans-gurmukhi',
  'noto-sans-gujarati',
  'noto-sans-tamil',
  'noto-sans-telugu',
  'noto-sans-kannada',
  'noto-sans-malayalam',
  'noto-sans-sinhala',
  'noto-sans-thai',
];

/// The bundled Noto families, in [notoFontFamilies] order.
List<ContentFontFamily> get bundledNotoFontFamilies => [
      for (final f in notoFontFamilies)
        if (f.isBundled) f,
    ];

/// The bundled families, in picker order.
List<ContentFontFamily> get bundledContentFontFamilies => [
      for (final f in contentFontFamilies)
        if (f.isBundled) f,
    ];

bool _licensesRegistered = false;

/// Adds the OFL text of every bundled family to Flutter's [LicenseRegistry] (ARCH §17.8), for a
/// host that shows licences: the app's Settings > About > Open-source licences screen
/// (FIX-LICENSES) calls this through the editor barrel. Safe to call more than once.
void registerContentFontLicenses({AssetBundle? bundle}) {
  if (_licensesRegistered) return;
  _licensesRegistered = true;
  final assets = bundle ?? rootBundle;
  LicenseRegistry.addLicense(() async* {
    for (final f in bundledContentFontFamilies) {
      final String text;
      try {
        text = await assets.loadString(f.licenseAsset);
      } catch (_) {
        continue;
      }
      yield LicenseEntryWithLineBreaks(['${f.family} (video editor content font)'], text);
    }
  });
}
