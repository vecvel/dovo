// OWNER: S5-W
//
// The S5 privacy, terms and licence text (BUILD_PLAN v1.2 §1A S5-W; AI_STUDIO_PLAN D-61, D-62;
// ARCH v1.2 §5.2, §9.1): imported fonts are copies in Danaview's storage on the device (the picked
// file is never changed), kept with the editor projects (out of Android backups), deletable in
// Settings › Video editor › Fonts; caption presets are one file on the device, deletable in the
// Caption presets sheet; every rich-subtitle tool works on the device and uploads nothing; the
// terms ask for the right to use an imported font. S5 is on-device only: no host. The blocks are in
// the documents exactly when the build has DANAVIEW_AUTO_CAPTIONS. Licences: every bundled Noto
// family has its OFL text in the package. Run once plain and once with
// `--dart-define=DANAVIEW_AUTO_CAPTIONS=true`.

// ignore_for_file: implementation_imports, depend_on_referenced_packages

import 'dart:io';

import 'package:danaview_editor/src/app/strings/fonts_strings.dart';
import 'package:danaview_editor/src/app/strings/presets_strings.dart';
import 'package:danaview_editor_fonts/danaview_editor_fonts.dart' show notoFontFamilies;
import 'package:danaview_features/src/flags.dart';
import 'package:danaview_features/src/more/legal_texts.dart';
import 'package:flutter_test/flutter_test.dart';

Iterable<LegalBullet> _bulletsOf(LegalDocumentText doc) sync* {
  for (final section in doc.sections) {
    for (final block in section.blocks) {
      yield* block.bullets ?? const <LegalBullet>[];
    }
  }
}

String _text(Iterable<LegalBullet> bullets) => bullets.map((b) => '${b.lead ?? ''} ${b.text}').join('\n');

/// `<exclude domain="file" path="…"/>` paths of [section] in the app's Android rule file [file].
List<String> _excluded(String file, String section) {
  final xml = File('android/app/src/main/res/xml/$file').readAsStringSync().replaceAll(RegExp(r'<!--.*?-->', dotAll: true), '');
  final body = RegExp('<$section>(.*?)</$section>', dotAll: true).firstMatch(xml)?[1] ?? xml;
  return [for (final m in RegExp(r'<exclude\s+domain="file"\s+path="([^"]*)"\s*/>').allMatches(body)) m[1]!];
}

void main() {
  final stored = _text(richSubtitlesStoredBullets);
  final permissions = _text(richSubtitlesPermissionBullets);
  final choices = _text(richSubtitlesChoiceBullets);
  final terms = richSubtitlesTermsSection.blocks.map((b) => b.text ?? '').join('\n');

  test('imported fonts and caption presets: copies on this device, the pick unchanged, Android backups as projects', () {
    expect(stored, contains('Imported fonts'));
    expect(stored, contains('copied into'));
    expect(stored, contains('on this device'));
    expect(stored, contains('The file you picked is never changed'));
    expect(stored, contains('on Android they are not included in device backups'));
    expect(stored, contains('Caption presets'));
    expect(stored, contains('shared by all your projects'));
  });

  test('every rich-subtitle tool works on the device; a font import receives only the picked file', () {
    for (final tool in ['styling', 'word timings', 'karaoke', 'timing', 'emoji', 'fonts', 'presets', 'import and export']) {
      expect(permissions, contains(tool));
    }
    expect(permissions, contains('on your device'));
    expect(permissions, contains('Nothing is uploaded'));
    expect(permissions, contains('only the file you pick'));
  });

  test('choices name the places the app really offers (Settings › Video editor › Fonts, the Caption presets sheet)', () {
    expect(choices, contains('Settings › Video editor › Fonts'));
    expect(FontsStrings.section, 'Fonts', reason: 'the section the text names');
    expect(choices, contains('show in the app’s default font'));
    expect(FontsStrings.settingsDescription, contains('default font'));
    expect(FontsStrings.settingsDescription, isNot(contains('Figtree')));
    expect(choices, contains(PresetsStrings.title));
  });

  test('the terms ask for the right to use an imported font and point at the Noto licences', () {
    expect(terms, contains('right to use'));
    expect(terms, contains('restricts embedding'));
    expect(terms, contains(openSourceLicencesLocation));
    expect(terms, contains('Noto'));
  });

  test('every S5 bullet names its platforms (iPhone, iPad and Android: the editor is hidden on desktop)', () {
    for (final b in [...richSubtitlesStoredBullets, ...richSubtitlesPermissionBullets, ...richSubtitlesChoiceBullets]) {
      expect(b.text, startsWith('On iPhone, iPad and Android'), reason: b.lead ?? b.text);
    }
    expect(terms, startsWith('On iPhone, iPad and Android'));
  });

  test('the S5 text names no host and no third party (S5 is on-device only, ARCH v1.2 §9.1)', () {
    for (final text in [stored, permissions, choices, terms]) {
      expect(text, isNot(matches(RegExp(r'https?://|\.(com|net|org|co)\b'))));
    }
  });

  test('the text is in the policy and the terms exactly when the build has DANAVIEW_AUTO_CAPTIONS', () {
    final policyBullets = _bulletsOf(privacyPolicyText).toList();
    for (final bullet in [...richSubtitlesStoredBullets, ...richSubtitlesPermissionBullets, ...richSubtitlesChoiceBullets]) {
      expect(policyBullets.contains(bullet), FeatureFlags.richSubtitles, reason: bullet.lead ?? bullet.text);
    }
    final headings = termsOfUseText.sections.map((s) => s.heading).toList();
    expect(headings.contains(richSubtitlesTermsSection.heading), FeatureFlags.richSubtitles);
    if (FeatureFlags.richSubtitles) {
      String sectionOf(LegalBullet b) =>
          privacyPolicyText.sections.firstWhere((s) => s.blocks.any((x) => x.bullets?.contains(b) ?? false)).heading;
      expect(sectionOf(richSubtitlesStoredBullets.first), 'What Danaview stores on your device');
      expect(sectionOf(richSubtitlesPermissionBullets.first), 'Files and permissions');
      expect(sectionOf(richSubtitlesChoiceBullets.first), 'Your choices');
      // Right after the editor's own terms.
      expect(headings.indexOf(richSubtitlesTermsSection.heading), headings.indexOf('Editing and exports') + 1);
    }
  });

  test('Android keeps the editor tree (imported fonts, presets) out of Auto Backup, cloud backup and transfer', () {
    expect(_excluded('danaview_backup_rules.xml', 'full-backup-content'), contains('danaview/editor'));
    expect(_excluded('danaview_data_extraction_rules.xml', 'cloud-backup'), contains('danaview/editor'));
    expect(_excluded('danaview_data_extraction_rules.xml', 'device-transfer'), contains('danaview/editor'));
  });

  test('licences: every Noto family is bundled with its OFL text (FONTS.md records the upstream)', () {
    expect(notoFontFamilies, hasLength(13));
    for (final f in notoFontFamilies) {
      expect(f.isBundled, isTrue, reason: f.id);
      final ofl = File('packages/danaview_editor_fonts/noto/${f.dir}/OFL.txt');
      expect(ofl.existsSync(), isTrue, reason: f.dir);
      expect(ofl.readAsStringSync(), contains('SIL OPEN FONT LICENSE'), reason: f.dir);
    }
    final fontsMd = File('packages/danaview_editor_fonts/FONTS.md').readAsStringSync();
    expect(fontsMd, contains('SIL Open Font License'));
    for (final f in notoFontFamilies) {
      expect(fontsMd, contains('`noto/${f.dir}/'), reason: '${f.family}: provenance row');
    }
  });
}
