// OWNER: HOM-23
//
// The page the file card and the Quick Look stand-in share: the document top bar over a centred,
// scrolling column (at most 480 wide) that starts with the file's type tile.

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter/widgets.dart';

import '../router/viewer_file.dart';
import 'document_format.dart';
import 'viewer_bar.dart';

/// A document page for [file]: its type tile, then [children].
class DocumentCardPage extends StatelessWidget {
  /// The page; [onClose] shows the top bar's back button.
  const DocumentCardPage({super.key, required this.file, required this.children, this.onClose, this.showTopBar = true});

  /// The file.
  final ViewerFile file;

  /// What follows the type tile.
  final List<Widget> children;

  /// Closes the viewer.
  final VoidCallback? onClose;

  /// Whether the page draws its own top bar.
  final bool showTopBar;

  @override
  Widget build(BuildContext context) {
    final body = SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(DovoSpacing.lg, DovoSpacing.xl, DovoSpacing.lg, DovoSpacing.xl),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 480),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                width: 88,
                height: 88,
                alignment: Alignment.center,
                decoration: const BoxDecoration(
                  color: DovoColors.surfaceElevated,
                  borderRadius: DovoRadius.xlAll,
                  border: DovoBorders.all,
                ),
                child: DovoIcon(documentIcon(file), size: 44, color: documentAccent(file), semanticLabel: documentTypeLabel(file)),
              ),
              const SizedBox(height: DovoSpacing.lg),
              ...children,
            ],
          ),
        ),
      ),
    );
    return ColoredBox(
      color: DovoColors.background,
      child: Column(
        children: [
          if (showTopBar) DocumentTopBar(title: file.displayName, subtitle: documentTypeLabel(file), onClose: onClose),
          Expanded(child: ClipRect(child: body)),
        ],
      ),
    );
  }
}
