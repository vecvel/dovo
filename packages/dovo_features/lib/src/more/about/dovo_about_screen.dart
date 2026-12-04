// OWNER: UX-42 (Open-source licences row: FIX-LICENSES)

import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:dovo_platform/dovo_platform.dart';

import '../../library/library_actions.dart';
import 'app_info.dart';
import 'legal_texts.dart';
import '../settings/settings_widgets.dart';

/// App identity, version, the legal pages, the open-source licences and support.
class DovoAboutScreen extends ConsumerWidget {
  const DovoAboutScreen({
    super.key,
    required this.onBack,
    required this.onOpenPrivacy,
    required this.onOpenTerms,
    this.onOpenLicenses,
  });

  final VoidCallback onBack;
  final VoidCallback onOpenPrivacy;
  final VoidCallback onOpenTerms;

  /// Opens Settings › About › Open-source licences (UX-42); null hides the row.
  final VoidCallback? onOpenLicenses;

  /// There is no mail client hand-off in the app, so tapping the address copies it.
  Future<void> _copyEmail(BuildContext context, String email) async {
    await Clipboard.setData(ClipboardData(text: email));
    if (context.mounted) showDovoSuccess(context, 'Email address copied');
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final email = ref.watch(supportEmailProvider);
    return Scaffold(
      backgroundColor: DovoColors.background,
      body: DovoLibraryFrame(
        topBar: DovoLibraryTopBar(title: 'About', subtitle: 'Version and support', onBack: onBack),
        body: LayoutBuilder(
          builder: (context, constraints) {
            final insets = DovoSpacing.pageInsets(constraints.maxWidth);
            return DovoFrameScrollView(
              padding: insets.copyWith(
                top: dovoInnerTopInset,
                bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl,
              ),
              children: [
                const _Identity(),
                const DovoLibrarySectionHeader('Legal', topSpacing: DovoSpacing.section),
                DovoLibraryGroup(
                  children: [
                    SettingsNavRow(
                      icon: DovoIcons.privacy,
                      title: 'Privacy Policy',
                      subtitle: 'Everything stays on your device',
                      onTap: onOpenPrivacy,
                    ),
                    SettingsNavRow(
                      icon: DovoIcons.legal,
                      title: 'Terms of Use',
                      subtitle: 'Rules for using Dovo',
                      onTap: onOpenTerms,
                    ),
                    if (onOpenLicenses case final open?)
                      SettingsNavRow(
                        icon: DovoIcons.licences,
                        title: 'Open-source licences',
                        subtitle: 'Software, fonts and models in Dovo',
                        onTap: open,
                      ),
                  ],
                ),
                if (email != null) ...[
                  const DovoLibrarySectionHeader('Support'),
                  DovoLibraryGroup(
                    children: [
                      SettingsNavRow(
                        icon: DovoIcons.mail,
                        title: 'Contact support',
                        subtitle: email,
                        subtitleMaxLines: 1,
                        trailing: const DovoIcon(DovoIcons.copy, size: 20, color: DovoColors.textMuted),
                        semanticLabel: 'Contact support, $email. Copy address',
                        onTap: () => _copyEmail(context, email),
                      ),
                    ],
                  ),
                ],
                const SizedBox(height: DovoSpacing.xl),
                const Text(dovoCopyright, textAlign: TextAlign.center, style: DovoTextStyles.caption),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _Identity extends StatelessWidget {
  const _Identity();

  @override
  Widget build(BuildContext context) {
    // In line with the section titles and the text inside the cards below.
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: DovoRowMetrics.inset),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const DovoLogo(size: 76, semanticLabel: 'Dovo logo'),
          const SizedBox(height: DovoSpacing.lg),
          Semantics(
            header: true,
            child: Text(
              'Dovo',
              style: DovoTextStyles.largeTitle.copyWith(fontSize: 24),
            ),
          ),
          const SizedBox(height: DovoSpacing.xs),
          const Text(
            'Version $dovoAppVersion (build $dovoBuildNumber)',
            style: DovoTextStyles.caption,
          ),
          const SizedBox(height: DovoSpacing.lg),
          Text(
            'One private home on your device for your media, documents and camera. Dovo plays '
            'almost any video or audio format, lets you view, annotate and sign PDFs and documents, '
            'and captures scans and media. Your library, history and settings stay on your device.',
            style: DovoTextStyles.bodySecondary.copyWith(height: 1.5),
          ),
        ],
      ),
    );
  }
}
