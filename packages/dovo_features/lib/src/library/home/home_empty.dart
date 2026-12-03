// The Library's empty states (owner 2026-12-02): one card ([DovoEmptyCard]) for the Home and each
// of its tabs, with the tab's own illustration and buttons. Import opens the import sheet; Open
// file and Open link come from the Home ([HomeOpenActionsScope]).

import 'package:dovo_ui_kit/dovo_ui_kit.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import '../import/import_providers.dart';
import '../import/import_sheet.dart';

/// Which part of the Library is empty.
enum LibraryEmptyKind {
  /// The Home (or every kind at once): Import, Open file, Open link.
  home,

  /// The Videos tab: Import videos, Open link.
  videos,

  /// The Photos tab: Import photos.
  photos,

  /// The Documents tab: Import documents, Open file.
  documents,
}

/// The Home's Open file and Open link, for the empty states of its tabs.
class HomeOpenActionsScope extends InheritedWidget {
  const HomeOpenActionsScope({super.key, required this.onOpenFile, required this.onOpenLink, required super.child});

  final VoidCallback onOpenFile;
  final VoidCallback onOpenLink;

  /// The nearest scope, or null outside a Home.
  static HomeOpenActionsScope? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<HomeOpenActionsScope>();

  @override
  bool updateShouldNotify(HomeOpenActionsScope oldWidget) =>
      onOpenFile != oldWidget.onOpenFile || onOpenLink != oldWidget.onOpenLink;
}

/// The empty card of [kind]. [title] and [message] replace the kind's own words when set.
class LibraryEmptyCard extends ConsumerWidget {
  const LibraryEmptyCard({super.key, required this.kind, this.title, this.message});

  final LibraryEmptyKind kind;
  final String? title;
  final String? message;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final canImport = ref.watch(importServiceProvider) != null;
    final open = HomeOpenActionsScope.maybeOf(context);
    final buttons = <(String, IconData, VoidCallback)>[
      if (canImport)
        (
          switch (kind) {
            LibraryEmptyKind.home => 'Import',
            LibraryEmptyKind.videos => 'Import videos',
            LibraryEmptyKind.photos => 'Import photos',
            LibraryEmptyKind.documents => 'Import documents',
          },
          DovoIcons.import,
          () => showImportSheet(context),
        ),
      if (open != null && (kind == LibraryEmptyKind.home || kind == LibraryEmptyKind.documents))
        ('Open file', DovoIcons.file, open.onOpenFile),
      if (open != null && (kind == LibraryEmptyKind.home || kind == LibraryEmptyKind.videos))
        ('Open link', DovoIcons.link, open.onOpenLink),
    ];
    return DovoEmptyCard(
        key: ValueKey('library-empty-${kind.name}'),
        art: switch (kind) {
          LibraryEmptyKind.home => DovoEmptyArtKind.library,
          LibraryEmptyKind.videos => DovoEmptyArtKind.videos,
          LibraryEmptyKind.photos => DovoEmptyArtKind.photos,
          LibraryEmptyKind.documents => DovoEmptyArtKind.documents,
        },
        title: title ??
            switch (kind) {
              LibraryEmptyKind.home => 'Your library is empty',
              LibraryEmptyKind.videos => 'No videos yet',
              LibraryEmptyKind.photos => 'No photos yet',
              LibraryEmptyKind.documents => 'No documents yet',
            },
        message: message ??
            switch (kind) {
              LibraryEmptyKind.home => 'Import or open your first file.',
              LibraryEmptyKind.videos => 'Videos you import show up here.',
              LibraryEmptyKind.photos => 'Photos you import show up here.',
              LibraryEmptyKind.documents => 'Imported documents show up here.',
            },
        actions: [
          for (final (index, (label, icon, onPressed)) in buttons.indexed)
            index == 0
                ? DovoButton.primary(label: label, icon: icon, onPressed: onPressed)
                : DovoButton.secondary(label: label, icon: icon, onPressed: onPressed),
        ],
    );
  }
}

/// A tab's empty state centred in the space the slivers before it leave, down to the bottom of the
/// page (above the tab bar), with the page's side [gutter]s. Use it as the scroll view's last sliver.
class SliverEmptyFill extends StatelessWidget {
  const SliverEmptyFill({super.key, required this.child, this.gutter = EdgeInsets.zero});

  final Widget child;
  final EdgeInsets gutter;

  @override
  Widget build(BuildContext context) => SliverFillRemaining(
        hasScrollBody: false,
        child: Padding(
          padding: EdgeInsets.only(left: gutter.left, right: gutter.right, bottom: MediaQuery.paddingOf(context).bottom),
          child: Center(child: child),
        ),
      );
}
