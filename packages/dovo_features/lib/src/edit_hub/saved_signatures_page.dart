// Edit › Document › Saved signatures: the Sign tool's saved signatures (add, rename, delete).

import 'package:dovo_documents/dovo_documents.dart' show SavedSignaturesSettingsSection, SignatureStore;
import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:material_ui/material_ui.dart';

import '../library/library_widgets.dart' show DovoFrameScrollView, DovoLibraryFrame, DovoLibraryTopBar, dovoInnerTopInset;

/// Opens Edit › Document › Saved signatures on [store] (add, rename, delete).
Future<void> openEditHubSavedSignatures(BuildContext context, SignatureStore store) =>
    Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => _SavedSignaturesPage(store: store)));

class _SavedSignaturesPage extends StatelessWidget {
  const _SavedSignaturesPage({required this.store});

  final SignatureStore store;

  @override
  Widget build(BuildContext context) {
    // A Scaffold, like every pushed page: its Material gives the texts the kit's style.
    return Scaffold(
      backgroundColor: DovoColors.background,
      body: DovoLibraryFrame(
        topBar: DovoLibraryTopBar(
          title: 'Saved signatures',
          subtitle: 'Used by Sign in any PDF',
          onBack: () => Navigator.of(context).maybePop(),
        ),
        body: LayoutBuilder(
          builder: (context, constraints) => DovoFrameScrollView(
            padding: DovoSpacing.pageInsets(constraints.maxWidth).copyWith(
              top: dovoInnerTopInset,
              bottom: MediaQuery.paddingOf(context).bottom + DovoSpacing.xxl,
            ),
            children: [SavedSignaturesSettingsSection(store: store)],
          ),
        ),
      ),
    );
  }
}
