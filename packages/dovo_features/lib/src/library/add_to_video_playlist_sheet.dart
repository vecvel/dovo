import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import 'library_actions.dart';
import 'library_format.dart';
import 'library_providers.dart';
import 'library_widgets.dart';

/// Lets the user pick (or create) a video playlist for [items] and reports the result as a toast.
Future<void> showDovoAddToVideoPlaylistSheet(BuildContext context, List<MediaRef> items) {
  if (items.isEmpty) return Future.value();
  return showDovoSheet<void>(
    context,
    title: items.length == 1 ? 'Add to video playlist' : 'Add ${items.length} videos to video playlist',
    builder: (context) => _DovoAddToVideoPlaylistSheet(items: items),
  );
}

class _DovoAddToVideoPlaylistSheet extends ConsumerWidget {
  const _DovoAddToVideoPlaylistSheet({required this.items});

  final List<MediaRef> items;

  Future<void> _add(BuildContext context, WidgetRef ref, String videoPlaylist) async {
    final navigator = Navigator.of(context);
    await addToVideoPlaylistWithFeedback(context, ref, videoPlaylist, items);
    if (navigator.mounted) navigator.pop();
  }

  Future<void> _createAndAdd(BuildContext context, WidgetRef ref) async {
    final created = await promptNewVideoPlaylist(context, ref);
    if (created == null || !context.mounted) return;
    await _add(context, ref, created);
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final videoPlaylists = ref.watch(libraryControllerProvider.select((s) => s.videoPlaylists));
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        DovoLibraryRow(
          leading: const DovoIconTile(DovoIcons.add),
          title: 'New video playlist…',
          onTap: () => _createAndAdd(context, ref),
        ),
        if (videoPlaylists.isEmpty)
          const Padding(
            padding: EdgeInsets.fromLTRB(0, 8, 0, 4),
            child: Text(
              "You don't have any video playlists yet. Create one to start collecting videos.",
              style: DovoTextStyles.caption,
            ),
          )
        else
          for (final videoPlaylist in videoPlaylists)
            // Each row draws the divider above it, under its text.
            DovoGroupScope(
              corners: DovoRadius.controlAll,
              inCard: false,
              divided: true,
              child: DovoLibraryRow(
                leading: const DovoIconTile(DovoIcons.videoPlaylist),
                title: videoPlaylist.name,
                subtitle: videoPlaylist.itemCount == 0 ? 'No videos yet' : formatCount(videoPlaylist.itemCount, 'video'),
                onTap: () => _add(context, ref, videoPlaylist.name),
              ),
            ),
      ],
    );
  }
}
