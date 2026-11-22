// The phone's More page (owner request 2026-11-22): [AppMoreScreen] is the features package's
// DanaviewMoreScreen with this build's saved signatures. The Saved signatures row shows with
// DANAVIEW_FILES_HOME on where the platform reports the PDF sign tool and the store is wired (the
// same providers as Settings › Privacy's rows, HOM-30), with the count as its value.

import 'package:danaview_documents/danaview_documents.dart' show SignatureListBuilder;
import 'package:danaview_features/danaview_features.dart';
import 'package:danaview_pdf/danaview_pdf.dart' show PdfTool;
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'files_home_wiring.dart' show filesHomeWired;
import 'pdf_tools_wiring.dart' show pdfToolsSupportedProvider, signatureStoreProvider;

/// The More page with the saved signatures of this build; the callbacks are the router's.
class AppMoreScreen extends ConsumerWidget {
  const AppMoreScreen({
    super.key,
    required this.onNavigate,
    required this.onOpenSettings,
    required this.onOpenPrivacy,
    required this.onOpenSavedSignatures,
    required this.onOpenHelp,
    required this.onOpenLicences,
    this.onBack,
  });

  final ValueChanged<SettingsDestination> onNavigate;
  final VoidCallback onOpenSettings;
  final VoidCallback onOpenPrivacy;
  final VoidCallback onOpenSavedSignatures;
  final VoidCallback onOpenHelp;
  final VoidCallback onOpenLicences;
  final VoidCallback? onBack;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final store = filesHomeWired ? ref.watch(signatureStoreProvider) : null;
    final tools = store == null ? const <PdfTool>{} : ref.watch(pdfToolsSupportedProvider).valueOrNull ?? const {};
    final signatures = store != null && tools.contains(PdfTool.sign);
    return DanaviewMoreScreen(
      onBack: onBack,
      onNavigate: onNavigate,
      onOpenSettings: onOpenSettings,
      onOpenPrivacy: onOpenPrivacy,
      onOpenSavedSignatures: signatures ? onOpenSavedSignatures : null,
      savedSignaturesValue: signatures
          ? (context, row) => SignatureListBuilder(
                store: store,
                builder: (context, list) => row(list == null ? null : '${list.length}'),
              )
          : null,
      onOpenHelp: onOpenHelp,
      onOpenLicences: onOpenLicences,
    );
  }
}
