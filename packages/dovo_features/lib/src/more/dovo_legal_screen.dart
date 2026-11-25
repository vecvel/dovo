import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../library/home/leading_space_trim.dart';
import '../library/library_widgets.dart';
import 'app_info.dart';
import 'legal_texts.dart';

enum LegalDocument { privacy, terms }

/// The Privacy Policy or Terms of Use: a short summary card, then headed sections of
/// paragraphs and bullet lists at a comfortable reading width.
class DovoLegalScreen extends ConsumerWidget {
  const DovoLegalScreen({super.key, required this.document, required this.onBack});

  final LegalDocument document;
  final VoidCallback onBack;

  static const TextStyle _paragraphStyle = TextStyle(
    fontSize: 15,
    height: 1.55,
    color: DovoColors.textSecondary,
  );

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final text = switch (document) {
      LegalDocument.privacy => privacyPolicyText,
      LegalDocument.terms => termsOfUseText,
    };
    final email = ref.watch(supportEmailProvider);

    return Scaffold(
      backgroundColor: DovoColors.background,
      body: DovoLibraryFrame(
        topBar: DovoLibraryTopBar(
          title: text.title,
          subtitle: switch (document) {
            LegalDocument.privacy => 'What stays on your device',
            LegalDocument.terms => 'The rules for using Dovo',
          },
          onBack: onBack,
        ),
        body: LayoutBuilder(
          builder: (context, constraints) {
            final insets = DovoSpacing.pageInsets(constraints.maxWidth);
            return ListView(
              padding: insets.copyWith(
                top: MediaQuery.paddingOf(context).top + dovoInnerTopInset,
                bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl,
              ),
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    // Its capitals, not its line box, sit dovoInnerTopInset under the bar.
                    const LeadingSpaceTrim.toFirstText(
                      child: Text('Effective $legalEffectiveDate', style: DovoTextStyles.caption),
                    ),
                    const SizedBox(height: DovoSpacing.lg),
                    if (document == LegalDocument.privacy)
                      _Summary(text.summary, icon: DovoIcons.privacy)
                    else
                      _Summary(text.summary, icon: DovoIcons.legal),
                    for (final section in text.sections) _section(section),
                    if (email != null) _section(_contact(text, email)),
                    const SizedBox(height: DovoSpacing.xxl),
                    const Text(dovoCopyright, style: DovoTextStyles.caption),
                  ],
                ),
              ],
            );
          },
        ),
      ),
    );
  }

  static LegalSection _contact(LegalDocumentText text, String email) =>
      LegalSection('Contact', [LegalBlock.paragraph('${text.contactPrompt} Email $email.')]);

  Widget _section(LegalSection section) {
    return Padding(
      padding: const EdgeInsets.only(top: DovoSpacing.xl),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            header: true,
            child: Text(section.heading, style: DovoTextStyles.title),
          ),
          for (final block in section.blocks) ...[
            const SizedBox(height: DovoSpacing.sm),
            if (block.bullets case final bullets?)
              for (final (index, item) in bullets.indexed)
                Padding(
                  padding: EdgeInsets.only(top: index == 0 ? 0 : DovoSpacing.sm),
                  child: _Bullet(item, style: _paragraphStyle),
                )
            else
              Text(block.text!, style: _paragraphStyle),
          ],
        ],
      ),
    );
  }
}

class _Summary extends StatelessWidget {
  const _Summary(this.text, {required this.icon});

  final String text;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    return DovoSurface(
      color: DovoColors.surface,
      padding: const EdgeInsets.all(DovoSpacing.lg),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          DovoIconTile(icon, size: 36),
          const SizedBox(width: DovoSpacing.md),
          Expanded(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('The short version', style: DovoTextStyles.headline),
                const SizedBox(height: DovoSpacing.xs),
                Text(text, style: DovoTextStyles.body.copyWith(height: 1.5)),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _Bullet extends StatelessWidget {
  const _Bullet(this.item, {required this.style});

  final LegalBullet item;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    // The dot sits on the first line's centre whatever the text scale.
    final lineHeight = MediaQuery.textScalerOf(context).scale(style.fontSize!) * style.height!;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 20,
          height: lineHeight,
          child: const Align(
            alignment: AlignmentDirectional.centerStart,
            child: SizedBox.square(
              dimension: 6,
              child: DecoratedBox(
                decoration: BoxDecoration(color: DovoColors.textSecondary, shape: BoxShape.circle),
              ),
            ),
          ),
        ),
        Expanded(
          child: Text.rich(
            TextSpan(
              children: [
                if (item.lead != null)
                  TextSpan(
                    text: '${item.lead}. ',
                    style: const TextStyle(fontWeight: FontWeight.w600, color: DovoColors.textPrimary),
                  ),
                TextSpan(text: item.text),
              ],
            ),
            style: style,
          ),
        ),
      ],
    );
  }
}
