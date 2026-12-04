// OWNER: UX-30
// EXTENDED: AIS-22 (the Noto script families of D-60, per-family scripts and weights)
//
// The content-font catalog (ARCH §17.8, D-30): stable ids (stored in projects as
// `TextStyleSpec.fontFamily` / subtitle styles), family names, which styles and scripts each family
// has, and its files. The editor's FontCatalog (dovo_video, UX-30) builds on this list.
//
// Only Figtree, the default content font, ships in the app (its files are this package's
// `fonts/figtree/`). Every other family downloads on demand (ContentFontStore) from the
// foundry's official repository at a pinned commit; each [ContentFontFile] records the URL, the
// exact size and the SHA-256, and the store checks both before a font is used. The files are
// byte-identical to the ones the app bundled before (test_fixtures/fonts/catalog keeps them for the
// tests, which check every entry against them). Bump [contentFontCatalogRevision] when a file
// changes, so a partial download of the old file is never resumed.
//
// The OFL texts of every family stay in the app (`fonts/<dir>/OFL.txt`; the Noto families share
// `noto/OFL.txt`, one text for the whole project), so Settings > About > Open-source licences lists
// every family whether it is downloaded or not.

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

/// The package name content-font families are registered under.
const String contentFontsPackage = 'dovo_render';

/// The revision of the downloadable files below (recorded with every partial download).
const int contentFontCatalogRevision = 1;

/// The google/fonts commit the curated families are downloaded from (main on 2026-10-14).
const String _googleFonts = 'https://raw.githubusercontent.com/google/fonts/67bc647ce1910e92f461bcc82aae30f21d21a9cc/ofl';

/// The Noto project commit the Noto families are downloaded from (main on 2026-11-22).
const String _notoFonts = 'https://raw.githubusercontent.com/notofonts/notofonts.github.io/c6f674cf56243b4c0b650134a9020e047eab702e/fonts';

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

/// One downloadable file of a family (ARCH §17.8).
@immutable
final class ContentFontFile {
  /// Creates a file entry.
  const ContentFontFile(this.name, this.url, {required this.bytes, required this.sha256});

  /// Local file name (`Inter-VF.ttf`).
  final String name;

  /// The pinned upstream URL.
  final String url;

  /// Exact size in bytes.
  final int bytes;

  /// Lowercase hex SHA-256.
  final String sha256;
}

/// One family of the catalog (ARCH §17.8).
@immutable
final class ContentFontFamily {
  /// Creates a family entry.
  const ContentFontFamily({
    required this.id,
    required this.family,
    required this.category,
    required this.dir,
    required this.scripts,
    this.weights = const [400, 700],
    this.hasBold = true,
    this.hasItalic = true,
    this.folder = 'fonts',
    this.files = const [],
  });

  /// Stable id stored in projects (lowercase, never changes once shipped).
  final String id;

  /// The family name ("Playfair Display").
  final String family;

  /// The look of the family.
  final ContentFontCategory category;

  /// Directory of the family's files (below `fonts/` or `noto/` in this package for the licence,
  /// and below the store's folder once downloaded).
  final String dir;

  /// The scripts the family supports (`FontScript` names of the dovo_video core).
  final List<String> scripts;

  /// The upright weights the files declare (italic faces follow the same weights).
  final List<int> weights;

  /// Whether the family has a bold weight (otherwise bold is synthesized).
  final bool hasBold;

  /// Whether the family has an italic style (otherwise italic is synthesized).
  final bool hasItalic;

  /// Licence folder of the family: `fonts` (curated set) or `noto` (D-60).
  final String folder;

  /// The files to download; empty for a family that ships in the app.
  final List<ContentFontFile> files;

  /// The family name Flutter resolves for this package's font (`packages/dovo_render/<family>`),
  /// for the bundled family and the downloaded ones alike.
  String get packagedFamily => 'packages/$contentFontsPackage/$family';

  /// Asset key of the family's OFL text (the Noto families share one).
  String get licenseAsset => isNoto ? 'packages/$contentFontsPackage/noto/OFL.txt' : 'packages/$contentFontsPackage/$folder/$dir/OFL.txt';

  /// Whether the family ships in the app (no download needed).
  bool get isBundled => files.isEmpty;

  /// Bytes to download for the family (0 when bundled).
  int get downloadBytes => files.fold(0, (sum, f) => sum + f.bytes);

  /// Whether this is one of the Noto script families of D-60.
  bool get isNoto => folder == 'noto';

  @override
  bool operator ==(Object other) => other is ContentFontFamily && other.id == id;

  @override
  int get hashCode => id.hashCode;

  @override
  String toString() => 'ContentFontFamily($id, $family)';
}

/// The id of the default content font (Figtree, matching `TextStyleSpec`'s default; it ships in the
/// app).
const String defaultContentFontId = 'figtree';

/// Every family of the catalog: the curated ones, then the Noto ones.
const List<ContentFontFamily> allContentFontFamilies = [...contentFontFamilies, ...notoFontFamilies];

/// Ids of the families that ship in the app.
Set<String> get bundledContentFontIds => {
      for (final f in allContentFontFamilies)
        if (f.isBundled) f.id,
    };

bool _licensesRegistered = false;

/// Adds the OFL text of every curated family to Flutter's [LicenseRegistry] (ARCH §17.8), for a
/// host that shows licences: the app's Settings > About > Open-source licences screen
/// (FIX-LICENSES) calls this through the editor barrel. Safe to call more than once.
void registerContentFontLicenses({AssetBundle? bundle}) {
  if (_licensesRegistered) return;
  _licensesRegistered = true;
  final assets = bundle ?? rootBundle;
  LicenseRegistry.addLicense(() async* {
    for (final f in contentFontFamilies) {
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

/// The ten curated families in picker order (ARCH §17.8). Figtree ships in the app; the others
/// download on demand.
const List<ContentFontFamily> contentFontFamilies = [
  ContentFontFamily(
    id: 'figtree',
    family: 'Figtree',
    category: ContentFontCategory.sans,
    dir: 'figtree',
    scripts: ['latin'],
  ),
  ContentFontFamily(
    id: 'inter',
    family: 'Inter',
    category: ContentFontCategory.sans,
    dir: 'inter',
    scripts: ['latin', 'greek', 'cyrillic'],
    files: [
      ContentFontFile('Inter-VF.ttf', '$_googleFonts/inter/Inter%5Bopsz%2Cwght%5D.ttf',
          bytes: 876576, sha256: '29160a80ff49ddcab2c97711247e08b1fab27a484a329ce8b813d820dc559031'),
      ContentFontFile('Inter-Italic-VF.ttf', '$_googleFonts/inter/Inter-Italic%5Bopsz%2Cwght%5D.ttf',
          bytes: 906596, sha256: 'acd98e64795781b2058f07b18475e0ecee2a0fe2b42a49e2f9e37d0d6bf66ce6'),
    ],
  ),
  ContentFontFamily(
    id: 'montserrat',
    family: 'Montserrat',
    category: ContentFontCategory.sans,
    dir: 'montserrat',
    scripts: ['latin', 'cyrillic'],
    files: [
      ContentFontFile('Montserrat-VF.ttf', '$_googleFonts/montserrat/Montserrat%5Bwght%5D.ttf',
          bytes: 744936, sha256: '0f7b311b2f3279e4eef9b2f968bcdbab6e28f4daeb1f049f4f278a902bcd82f7'),
      ContentFontFile('Montserrat-Italic-VF.ttf', '$_googleFonts/montserrat/Montserrat-Italic%5Bwght%5D.ttf',
          bytes: 762376, sha256: '51607f316bc020e59f03cbf51543eecffbea501c0b31d73e5b82927c5cca442c'),
    ],
  ),
  ContentFontFamily(
    id: 'oswald',
    family: 'Oswald',
    category: ContentFontCategory.display,
    dir: 'oswald',
    hasItalic: false,
    scripts: ['latin', 'cyrillic'],
    files: [
      ContentFontFile('Oswald-VF.ttf', '$_googleFonts/oswald/Oswald%5Bwght%5D.ttf',
          bytes: 172088, sha256: '5b38c246e255a12f5712d640d56bcced0472466fc68983d2d0410ec0457c2817'),
    ],
  ),
  ContentFontFamily(
    id: 'bebas',
    family: 'Bebas Neue',
    category: ContentFontCategory.display,
    dir: 'bebasneue',
    hasBold: false,
    hasItalic: false,
    scripts: ['latin'],
    weights: [400],
    files: [
      ContentFontFile('BebasNeue-Regular.ttf', '$_googleFonts/bebasneue/BebasNeue-Regular.ttf',
          bytes: 61400, sha256: '08e4623805102d819f58601e46e345648846075e363b2ceb23313c2d1c83ec73'),
    ],
  ),
  ContentFontFamily(
    id: 'playfair',
    family: 'Playfair Display',
    category: ContentFontCategory.serif,
    dir: 'playfairdisplay',
    scripts: ['latin', 'cyrillic'],
    files: [
      ContentFontFile('PlayfairDisplay-VF.ttf', '$_googleFonts/playfairdisplay/PlayfairDisplay%5Bwght%5D.ttf',
          bytes: 300724, sha256: 'c40f2293766a503bc70cce9e512ef844a4ccb7cbcde792fe2ea31d191917d8d6'),
      ContentFontFile('PlayfairDisplay-Italic-VF.ttf', '$_googleFonts/playfairdisplay/PlayfairDisplay-Italic%5Bwght%5D.ttf',
          bytes: 278688, sha256: 'a5e26dc5e2e77fb2803a0bf02fd4f81ee136ec8dea863ccdb0c59a263b21378b'),
    ],
  ),
  ContentFontFamily(
    id: 'lora',
    family: 'Lora',
    category: ContentFontCategory.serif,
    dir: 'lora',
    scripts: ['latin', 'cyrillic'],
    files: [
      ContentFontFile('Lora-VF.ttf', '$_googleFonts/lora/Lora%5Bwght%5D.ttf',
          bytes: 212196, sha256: '822a6621ccbe8d97d20ac88c1c41f5615c9c2c202eaa75f272cd452aac6475a7'),
      ContentFontFile('Lora-Italic-VF.ttf', '$_googleFonts/lora/Lora-Italic%5Bwght%5D.ttf',
          bytes: 221232, sha256: '22d8d8854b53807aa664ca34f2031a9ed57a1d0dea296b8b96cdd3aad937a2b3'),
    ],
  ),
  ContentFontFamily(
    id: 'caveat',
    family: 'Caveat',
    category: ContentFontCategory.handwriting,
    dir: 'caveat',
    hasItalic: false,
    scripts: ['latin', 'cyrillic'],
    files: [
      ContentFontFile('Caveat-VF.ttf', '$_googleFonts/caveat/Caveat%5Bwght%5D.ttf',
          bytes: 403648, sha256: '0bdb6b660482d31531b3945849fba5916b3ef8695da7024a9e6b9ee3c4157988'),
    ],
  ),
  ContentFontFamily(
    id: 'pacifico',
    family: 'Pacifico',
    category: ContentFontCategory.handwriting,
    dir: 'pacifico',
    hasBold: false,
    hasItalic: false,
    scripts: ['latin', 'cyrillic'],
    weights: [400],
    files: [
      ContentFontFile('Pacifico-Regular.ttf', '$_googleFonts/pacifico/Pacifico-Regular.ttf',
          bytes: 329380, sha256: '5b6c0d5334a7bf77dea52b975c5a0c408878c0f7115ed5b6fb151f634b7bf701'),
    ],
  ),
  ContentFontFamily(
    id: 'jetbrains',
    family: 'JetBrains Mono',
    category: ContentFontCategory.mono,
    dir: 'jetbrainsmono',
    scripts: ['latin', 'greek', 'cyrillic'],
    files: [
      ContentFontFile('JetBrainsMono-VF.ttf', '$_googleFonts/jetbrainsmono/JetBrainsMono%5Bwght%5D.ttf',
          bytes: 187208, sha256: '48715a42ec242c21e9f02692891e147d022299a52e48d5e413e1a942193ffeda'),
      ContentFontFile('JetBrainsMono-Italic-VF.ttf', '$_googleFonts/jetbrainsmono/JetBrainsMono-Italic%5Bwght%5D.ttf',
          bytes: 191556, sha256: '85ae2a5cd3f56baf1ce1c21a851322c58e3d8fbe8e8ad4a4d090a820dd7fe558'),
    ],
  ),
];

/// The Noto script families (OFL-1.1, the static unhinted Regular and Bold of each family, from the
/// Noto project). They download on demand; ids never change once shipped.
const List<ContentFontFamily> notoFontFamilies = [
  ContentFontFamily(
    id: 'noto-sans-arabic',
    family: 'Noto Sans Arabic',
    category: ContentFontCategory.sans,
    dir: 'notosansarabic',
    hasItalic: false,
    folder: 'noto',
    scripts: ['arabic'],
    files: [
      ContentFontFile('NotoSansArabic-Regular.ttf', '$_notoFonts/NotoSansArabic/unhinted/ttf/NotoSansArabic-Regular.ttf',
          bytes: 142140, sha256: 'bd86ca02f087d7f3c3788ba458fb6b73744c7639ed276b8d870dba6def6c40d0'),
      ContentFontFile('NotoSansArabic-Bold.ttf', '$_notoFonts/NotoSansArabic/unhinted/ttf/NotoSansArabic-Bold.ttf',
          bytes: 141852, sha256: 'f4cb79f842a07d1bcf597879574358fb7010f73761396d1d0f2445dfedb4d2ca'),
    ],
  ),
  ContentFontFamily(
    id: 'noto-naskh-arabic',
    family: 'Noto Naskh Arabic',
    category: ContentFontCategory.serif,
    dir: 'notonaskharabic',
    hasItalic: false,
    folder: 'noto',
    scripts: ['arabic'],
    files: [
      ContentFontFile('NotoNaskhArabic-Regular.ttf', '$_notoFonts/NotoNaskhArabic/unhinted/ttf/NotoNaskhArabic-Regular.ttf',
          bytes: 158580, sha256: 'c34fdbd98af4dbc45ca192a23d2eeb77032add83086f5fe32957d23b3f36b221'),
      ContentFontFile('NotoNaskhArabic-Bold.ttf', '$_notoFonts/NotoNaskhArabic/unhinted/ttf/NotoNaskhArabic-Bold.ttf',
          bytes: 158172, sha256: '380ac34b249d336e1a43c21053df440594e1e3db8f75fabd4d85b649ca1ea4c6'),
    ],
  ),
  ContentFontFamily(
    id: 'noto-sans-hebrew',
    family: 'Noto Sans Hebrew',
    category: ContentFontCategory.sans,
    dir: 'notosanshebrew',
    hasItalic: false,
    folder: 'noto',
    scripts: ['hebrew'],
    files: [
      ContentFontFile('NotoSansHebrew-Regular.ttf', '$_notoFonts/NotoSansHebrew/unhinted/ttf/NotoSansHebrew-Regular.ttf',
          bytes: 16836, sha256: '04272f5600d0ec816d31d0df73b23aa8d3501ea359ebe820da31c11ffcf00853'),
      ContentFontFile('NotoSansHebrew-Bold.ttf', '$_notoFonts/NotoSansHebrew/unhinted/ttf/NotoSansHebrew-Bold.ttf',
          bytes: 16900, sha256: 'dfdb3056de1f4542b888c77a1a8a750548a802e271479f56e52152423b64dde8'),
    ],
  ),
  ContentFontFamily(
    id: 'noto-sans-devanagari',
    family: 'Noto Sans Devanagari',
    category: ContentFontCategory.sans,
    dir: 'notosansdevanagari',
    hasItalic: false,
    folder: 'noto',
    scripts: ['devanagari'],
    files: [
      ContentFontFile('NotoSansDevanagari-Regular.ttf', '$_notoFonts/NotoSansDevanagari/unhinted/ttf/NotoSansDevanagari-Regular.ttf',
          bytes: 184228, sha256: '9c7d935139ea6a1e6ad9dbac4f6d27ece1e04bca8123c8888d00a0f9df4724cd'),
      ContentFontFile('NotoSansDevanagari-Bold.ttf', '$_notoFonts/NotoSansDevanagari/unhinted/ttf/NotoSansDevanagari-Bold.ttf',
          bytes: 183412, sha256: 'ff2f76a23aad41e0608c2d7dbc4bacd247ff3bec78f0ec2a8fb106b561636e58'),
    ],
  ),
  ContentFontFamily(
    id: 'noto-sans-bengali',
    family: 'Noto Sans Bengali',
    category: ContentFontCategory.sans,
    dir: 'notosansbengali',
    hasItalic: false,
    folder: 'noto',
    scripts: ['bengali'],
    files: [
      ContentFontFile('NotoSansBengali-Regular.ttf', '$_notoFonts/NotoSansBengali/unhinted/ttf/NotoSansBengali-Regular.ttf',
          bytes: 103704, sha256: '5dceda02816fece18ea6796f474f5d3170f1d862f21b1e809cdc94b1caa4b6ec'),
      ContentFontFile('NotoSansBengali-Bold.ttf', '$_notoFonts/NotoSansBengali/unhinted/ttf/NotoSansBengali-Bold.ttf',
          bytes: 102440, sha256: '2fe8d779e0f19576d1fc11e39f9154b4326a17b693215017dd1f5a8898c3f2c3'),
    ],
  ),
  ContentFontFamily(
    id: 'noto-sans-gurmukhi',
    family: 'Noto Sans Gurmukhi',
    category: ContentFontCategory.sans,
    dir: 'notosansgurmukhi',
    hasItalic: false,
    folder: 'noto',
    scripts: ['gurmukhi'],
    files: [
      ContentFontFile('NotoSansGurmukhi-Regular.ttf', '$_notoFonts/NotoSansGurmukhi/unhinted/ttf/NotoSansGurmukhi-Regular.ttf',
          bytes: 35956, sha256: '2454c944fda799d2861f11c03e492c453e33083dd1e8d99bd6baac8de71ad0f0'),
      ContentFontFile('NotoSansGurmukhi-Bold.ttf', '$_notoFonts/NotoSansGurmukhi/unhinted/ttf/NotoSansGurmukhi-Bold.ttf',
          bytes: 35712, sha256: 'd16804da302ecb2a7defe0502e65136870445fd88f9fddaef60b68d5f1ee7386'),
    ],
  ),
  ContentFontFamily(
    id: 'noto-sans-gujarati',
    family: 'Noto Sans Gujarati',
    category: ContentFontCategory.sans,
    dir: 'notosansgujarati',
    hasItalic: false,
    folder: 'noto',
    scripts: ['gujarati'],
    files: [
      ContentFontFile('NotoSansGujarati-Regular.ttf', '$_notoFonts/NotoSansGujarati/unhinted/ttf/NotoSansGujarati-Regular.ttf',
          bytes: 142760, sha256: '18727143b8eadade0a59dca80959ef784bf8d55e07285d1b4096594dbf829f0a'),
      ContentFontFile('NotoSansGujarati-Bold.ttf', '$_notoFonts/NotoSansGujarati/unhinted/ttf/NotoSansGujarati-Bold.ttf',
          bytes: 140812, sha256: '3ce0cf6e1d0bfe2ef5823772eeb2f25da28ec0c2c1d99c0fce529025723e61a1'),
    ],
  ),
  ContentFontFamily(
    id: 'noto-sans-tamil',
    family: 'Noto Sans Tamil',
    category: ContentFontCategory.sans,
    dir: 'notosanstamil',
    hasItalic: false,
    folder: 'noto',
    scripts: ['tamil'],
    files: [
      ContentFontFile('NotoSansTamil-Regular.ttf', '$_notoFonts/NotoSansTamil/unhinted/ttf/NotoSansTamil-Regular.ttf',
          bytes: 46600, sha256: '6634d9cc97a726e670df41281dd32b167a6b9b71f2036e19671ff08fdde0c292'),
      ContentFontFile('NotoSansTamil-Bold.ttf', '$_notoFonts/NotoSansTamil/unhinted/ttf/NotoSansTamil-Bold.ttf',
          bytes: 46428, sha256: '04a472e49fa83b387976756554fe179de631a950d79f652ebba14a39a44f5d71'),
    ],
  ),
  ContentFontFamily(
    id: 'noto-sans-telugu',
    family: 'Noto Sans Telugu',
    category: ContentFontCategory.sans,
    dir: 'notosanstelugu',
    hasItalic: false,
    folder: 'noto',
    scripts: ['telugu'],
    files: [
      ContentFontFile('NotoSansTelugu-Regular.ttf', '$_notoFonts/NotoSansTelugu/unhinted/ttf/NotoSansTelugu-Regular.ttf',
          bytes: 165212, sha256: 'dcb86a5da09365a2d73d725e429403dca988e6d50c1b1d564579a25dbc18bd29'),
      ContentFontFile('NotoSansTelugu-Bold.ttf', '$_notoFonts/NotoSansTelugu/unhinted/ttf/NotoSansTelugu-Bold.ttf',
          bytes: 165564, sha256: '44393b05a863057cc2cbfe86623fc20b906b00cf19a2ae9304cdd0f3608889db'),
    ],
  ),
  ContentFontFamily(
    id: 'noto-sans-kannada',
    family: 'Noto Sans Kannada',
    category: ContentFontCategory.sans,
    dir: 'notosanskannada',
    hasItalic: false,
    folder: 'noto',
    scripts: ['kannada'],
    files: [
      ContentFontFile('NotoSansKannada-Regular.ttf', '$_notoFonts/NotoSansKannada/unhinted/ttf/NotoSansKannada-Regular.ttf',
          bytes: 135488, sha256: '2870274619c2a4abe5d6b11fcb7c4a372eba765b6b7881d459b0eb0a609a68eb'),
      ContentFontFile('NotoSansKannada-Bold.ttf', '$_notoFonts/NotoSansKannada/unhinted/ttf/NotoSansKannada-Bold.ttf',
          bytes: 133868, sha256: 'e989c72f6fec5a0b3366af5f90e3ce8b2b8a350fc5286c6374f0353937e513f5'),
    ],
  ),
  ContentFontFamily(
    id: 'noto-sans-malayalam',
    family: 'Noto Sans Malayalam',
    category: ContentFontCategory.sans,
    dir: 'notosansmalayalam',
    hasItalic: false,
    folder: 'noto',
    scripts: ['malayalam'],
    files: [
      ContentFontFile('NotoSansMalayalam-Regular.ttf', '$_notoFonts/NotoSansMalayalam/unhinted/ttf/NotoSansMalayalam-Regular.ttf',
          bytes: 77312, sha256: 'cc39bb1f7d63b582a2aec1abf2469a43b805a3523a27e0a0eee8cd32702541d5'),
      ContentFontFile('NotoSansMalayalam-Bold.ttf', '$_notoFonts/NotoSansMalayalam/unhinted/ttf/NotoSansMalayalam-Bold.ttf',
          bytes: 75916, sha256: '165d635d82b0eb0a04275b92b9334c1ece679b99f263727c24c7c92ebcab51e9'),
    ],
  ),
  ContentFontFamily(
    id: 'noto-sans-sinhala',
    family: 'Noto Sans Sinhala',
    category: ContentFontCategory.sans,
    dir: 'notosanssinhala',
    hasItalic: false,
    folder: 'noto',
    scripts: ['latin', 'sinhala'],
    files: [
      ContentFontFile('NotoSansSinhala-Regular.ttf', '$_notoFonts/NotoSansSinhala/unhinted/ttf/NotoSansSinhala-Regular.ttf',
          bytes: 90296, sha256: '46d5b54952a624e6e3981e0968aecc5464f3b1081131dd7a1fcd42fbf7966471'),
      ContentFontFile('NotoSansSinhala-Bold.ttf', '$_notoFonts/NotoSansSinhala/unhinted/ttf/NotoSansSinhala-Bold.ttf',
          bytes: 88508, sha256: '438ce1325e788ec0501042dd6e798c0ec02231a42dbf42e72d17b338aa46742a'),
    ],
  ),
  ContentFontFamily(
    id: 'noto-sans-thai',
    family: 'Noto Sans Thai',
    category: ContentFontCategory.sans,
    dir: 'notosansthai',
    hasItalic: false,
    folder: 'noto',
    scripts: ['thai'],
    files: [
      ContentFontFile('NotoSansThai-Regular.ttf', '$_notoFonts/NotoSansThai/unhinted/ttf/NotoSansThai-Regular.ttf',
          bytes: 20960, sha256: 'd4303fe9c63ebb72759ca8b6d2040c8ae81689f7d08d7b91c656154382b49313'),
      ContentFontFile('NotoSansThai-Bold.ttf', '$_notoFonts/NotoSansThai/unhinted/ttf/NotoSansThai-Bold.ttf',
          bytes: 20600, sha256: '5227602d7f9108252cfb7d75d6f7b2a26bdb2fc2fa89a702f9063758fb2f86c7'),
    ],
  ),
];
