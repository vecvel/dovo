import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:dovo_data/dovo_data.dart';
import 'package:dovo_domain/dovo_domain.dart';
import 'package:dovo_ui_kit/dovo_ui_kit.dart';

import '../controllers/providers.dart';
import 'library_providers.dart';
import 'media_picker.dart';

/// Replaces the queue with [items] and starts playing. [shuffle] starts at a random item and
/// shuffles the rest, keeping the original order to restore when shuffle is turned off.
void dovoPlayItems(WidgetRef ref, List<MediaRef> items, {int startIndex = 0, bool shuffle = false}) {
  if (items.isEmpty) return;
  final queue = ref.read(queueControllerProvider.notifier);
  final start = shuffle ? math.Random().nextInt(items.length) : startIndex;
  queue.playFrom(items, startIndex: start).catchError((Object e) {
    debugPrint('[Library] playFrom failed: $e');
  });
  if (shuffle) queue.setShuffle(true);
}

String dovoErrorMessage(Object error) => switch (error) {
      MediaPickerException(:final message) => message,
      PlaylistException(:final message) => message,
      _ => 'Something went wrong. Please try again.',
    };

void showDovoError(BuildContext context, Object error) {
  if (error is! MediaPickerException && error is! PlaylistException) debugPrint('[Library] $error');
  DovoToast.show(context, dovoErrorMessage(error), kind: DovoToastKind.error, icon: DovoIcons.error);
}

void showDovoSuccess(BuildContext context, String message) {
  DovoToast.show(context, message, kind: DovoToastKind.success, icon: DovoIcons.checkCircle);
}

/// Asks for a name and creates the playlist; returns its stored name, or null when cancelled.
Future<String?> promptNewPlaylist(BuildContext context, WidgetRef ref) async {
  final library = ref.read(libraryControllerProvider.notifier);
  final name = await showDovoPrompt(
    context,
    title: 'New playlist',
    hint: 'Playlist name',
    confirmLabel: 'Create',
    prefixIcon: DovoIcons.playlist,
    validator: (value) => library.validatePlaylistName(value),
  );
  if (name == null) return null;
  try {
    return await library.createPlaylist(name);
  } on PlaylistException catch (e) {
    if (context.mounted) showDovoError(context, e);
    return null;
  }
}

/// Returns the new name, or null when cancelled or unchanged.
Future<String?> promptRenamePlaylist(BuildContext context, WidgetRef ref, String name) async {
  final library = ref.read(libraryControllerProvider.notifier);
  final newName = await showDovoPrompt(
    context,
    title: 'Rename playlist',
    initialValue: name,
    hint: 'Playlist name',
    confirmLabel: 'Rename',
    prefixIcon: DovoIcons.playlist,
    validator: (value) => library.validatePlaylistName(value, renaming: name),
  );
  if (newName == null || newName == name) return null;
  try {
    return await library.renamePlaylist(name, newName);
  } on PlaylistException catch (e) {
    if (context.mounted) showDovoError(context, e);
    return null;
  }
}

/// Asks before deleting a playlist; deleting never touches its videos.
Future<bool> confirmDeletePlaylist(BuildContext context, String name) {
  return showDovoConfirm(
    context,
    title: 'Delete playlist',
    message: '"$name" will be deleted. The videos stay on disk.',
    confirmLabel: 'Delete',
    destructive: true,
    icon: DovoIcons.delete,
  );
}

/// Adds [items] to [playlist] and reports the result as a toast.
Future<void> addToPlaylistWithFeedback(
  BuildContext context,
  WidgetRef ref,
  String playlist,
  List<MediaRef> items,
) async {
  try {
    final added = await ref.read(libraryControllerProvider.notifier).addToPlaylist(playlist, items);
    if (!context.mounted) return;
    if (added == 0) {
      DovoToast.show(
        context,
        items.length == 1 ? 'Already in $playlist' : 'These videos are already in $playlist',
        icon: DovoIcons.info,
      );
    } else {
      showDovoSuccess(
        context,
        items.length == 1 ? 'Added to $playlist' : 'Added ${added == 1 ? '1 video' : '$added videos'} to $playlist',
      );
    }
  } on PlaylistException catch (e) {
    if (context.mounted) showDovoError(context, e);
  }
}
